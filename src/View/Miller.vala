/***
    Copyright (c) 2015-2018 elementary LLC <https://elementary.io>

    This program is free software: you can redistribute it and/or modify it
    under the terms of the GNU Lesser General Public License version 3, as published
    by the Free Software Foundation.

    This program is distributed in the hope that it will be useful, but
    WITHOUT ANY WARRANTY; without even the implied warranties of
    MERCHANTABILITY, SATISFACTORY QUALITY, or FITNESS FOR A PARTICULAR
    PURPOSE. See the GNU General Public License for more details.

    You should have received a copy of the GNU General Public License along
    with this program. If not, see <http://www.gnu.org/licenses/>.

    Authors : Jeremy Wootten <jeremywootten@gmail.com>
***/

namespace Files.View {
    public class Miller : Files.AbstractSlot {
        private const int END_GAP = 120; // Space for manually expanding last slot
        private const int ANIMATION_RATE_MSEC = 1000 / 60 ;
        private const int AUTO_OPEN_DELAY_MSEC = 250;
        public unowned View.ViewContainer ctab { get; construct; }

        /* Need private copy of initial location as Miller
         * does not have its own Asyncdirectory object */
        public GLib.File root_location { get; set construct; }

        private Gtk.Box colpane;

        private uint scroll_to_slot_timeout_id = 0;

        private Gtk.ScrolledWindow scrolled_window;
        private double page_size;

        private Gtk.Viewport viewport;
        public Gtk.Adjustment hadj;
        public unowned View.Slot? current_slot;
        public unowned View.Slot? last_slot {
            get {
                return slot_list.last ().data;
            }
        }
        public GLib.List<View.Slot> slot_list = null;
        public int total_width = 0;

        private View.DetailsColumn? details = null;

        public override bool is_frozen {
            set {
                if (current_slot != null) {
                    current_slot.is_frozen = value;
                }
            }

            get {
                return current_slot == null || current_slot.is_frozen;
            }
        }

        public Miller (GLib.File loc, View.ViewContainer _ctab) {
            Object (
                location: loc,
                root_location: loc,
                ctab: _ctab
            );
        }

        construct {
            var prefs = (Files.Preferences.get_default ());
            prefs.notify["show-hidden-files"].connect ((s, p) => {
                show_hidden_files_changed (((Files.Preferences)s).show_hidden_files);
            });

            prefs.notify["show-file-preview"].connect (() => {
                on_slot_selection_changed (current_slot, current_slot.get_selected_files ());
            });

            colpane = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);

            viewport = new Gtk.Viewport (null, null) {
                shadow_type = Gtk.ShadowType.NONE
            };
            viewport.add (colpane);

            scrolled_window = new Gtk.ScrolledWindow (null, null) {
                child = viewport,
                hscrollbar_policy = Gtk.PolicyType.AUTOMATIC,
                vscrollbar_policy = Gtk.PolicyType.NEVER
            };

            main_paned.size_allocate.connect (() => {
                // Defer: changing the paned position during allocation would re-trigger allocation
                Idle.add (() => {
                    update_details_position ();
                    return Source.REMOVE;
                });
            });

            hadj = scrolled_window.get_hadjustment ();
            hadj.notify["page-size"].connect (() => {
                // Ignore many notififications where page_size has not changed
                if ((hadj.page_size - page_size).abs () > 12) {
                    this.page_size = hadj.page_size;
                    if (!swap_scroll_pending || get_monotonic_time () > swap_scroll_deadline) {
                        schedule_scroll_to_slot (current_slot);
                    }
                }
            });

            /* After a column and the preview were swapped, scroll in the same frame as the new
             * layout is sized (no animation): the swap then looks like one step */
            // Keep the preview next to the last column while the columns scroll
            hadj.value_changed.connect (update_details_position);

            hadj.changed.connect (() => {
                if (swap_scroll_pending && last_slot != null) {
                    if (get_monotonic_time () > swap_scroll_deadline) {
                        swap_scroll_pending = false;
                        return;
                    }

                    if (get_animating ()) {
                        cancel_animation ();
                    }

                    // Keep following while the new column gets its final width (after loading)
                    hadj.set_value (scroll_value_for_slot (last_slot));
                }
            });

            add_overlay_widget (scrolled_window);

            content_grid.show_all ();

            current_slot = null;
            add_location (root_location, null); /* current slot gets set by this */

            is_frozen = true;
        }

        ~Miller () {
            debug ("Miller destruct");
        }


        /** Creates a new slot in the host slot hpane.
         * Like Finder, a column opened by clicking a folder (or by auto-open) only shows the
         * folder's contents: the keyboard focus stays in the host column (@activate false). */
        public void add_location (GLib.File loc, View.Slot? host = null, bool activate = true) {
            truncate_with_details = null;
            var replaces_preview = details is Gtk.Widget;
            clear_file_details (); // In the same step as the column is added (no jump)
            /* Like Finder, going from folder to folder reuses the column after the host: only its
             * contents change, so the layout does not collapse and rebuild for every folder */
            var reusable = host != null ? slot_list.nth_data (host.slot_number + 1) : null;
            if (reusable != null && reusable.directory != null && !reusable.is_frozen &&
                !reusable.get_directory_view ().renaming) {

                reuse_slot (reusable, loc, host, activate, replaces_preview);
                return;
            }

            var guest = new View.Slot (loc, ctab, ViewMode.MILLER_COLUMNS);
            guest.slot_number = (host != null) ? host.slot_number + 1 : 0;
            guest.colpane = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
            guest.colpane.width_request = 2 * guest.width;
            guest.hpane = new Gtk.Paned (Gtk.Orientation.HORIZONTAL) {
                hexpand = true
            };

            guest.hpane.pack1 (guest.get_directory_view (), false, false);
            guest.hpane.pack2 (guest.colpane, true, true);
            // Full (default) width from the first frame, not only after loading: no layout jump
            guest.hpane.set_position (guest.width);
            guest.hpane.show_all ();

            connect_slot_signals (guest);

            if (host != null) {
                truncate_list_after_slot (host);
                host.select_gof_file (guest.file);
                host.colpane.add (guest.hpane);
            } else {
                this.colpane.add (guest.hpane);
            }

            slot_list.append (guest); // Must add to list before scrolling
            /* Notify view container of path change - will set tab to working and change pathbar.
             * After appending, so that the path bar and sidebar show the new (last) column */
            path_changed ();
            /* Only now load the folder: a folder still cached reports "done loading" at once, and
             * if that came before path_changed the tab would stay "loading" for ever (and ignore
             * sidebar clicks, which wait for the tab to finish loading) */
            if (host != null) {
                guest.initialize_directory ();
            }
            update_total_width_now ();
            if (activate || host == null) {
                // Must set the new slot to be  active here as the tab does not change (which normally sets its slot active)
                guest.set_active_state (true, true);
            } else {
                if (replaces_preview) {
                    request_swap_scroll (); // Swapped for the preview: in the same step, no animation
                } else {
                    schedule_scroll_to_slot (guest, true); // Show the new column
                }
            }
        }

        /* Switching from one previewed file to the next replaces the preview in one step, without
         * first removing it: removing it would let the columns take the whole width for a moment
         * (a visible jump). The new preview is swapped in once it is complete (images load
         * asynchronously), or after PREVIEW_MAX_WAIT_MSEC. */
        private const uint PREVIEW_DELAY_MSEC = 80; // Skip previews while keys repeat quickly
        private const uint PREVIEW_MAX_WAIT_MSEC = 400;
        private View.DetailsColumn? pending_details = null;
        private uint draw_file_details_timeout_id = 0;
        private uint pending_details_timeout_id = 0;
        private ulong pending_details_ready_id = 0;

        public void draw_file_details (Files.File file, Files.AbstractDirectoryView view) {
            cancel_pending_details ();
            if (file.is_folder ()) {
                return;
            }

            draw_file_details_timeout_id = Timeout.add (PREVIEW_DELAY_MSEC, () => {
                draw_file_details_timeout_id = 0;
                var new_details = new View.DetailsColumn (file, view);
                if (new_details.is_ready || (!(details is Gtk.Widget) && truncate_with_details == null)) {
                    show_details (new_details);
                    return Source.REMOVE;
                }

                pending_details = new_details;
                pending_details_ready_id = new_details.notify["is-ready"].connect (() => {
                    show_pending_details ();
                });
                pending_details_timeout_id = Timeout.add (PREVIEW_MAX_WAIT_MSEC, () => {
                    pending_details_timeout_id = 0;
                    show_pending_details ();
                    return Source.REMOVE;
                });

                return Source.REMOVE;
            });
        }

        private void show_pending_details () {
            var new_details = pending_details;
            cancel_pending_details (false);
            if (new_details != null) {
                show_details (new_details);
            }
        }

        private void cancel_pending_details (bool destroy_pending = true) {
            if (draw_file_details_timeout_id > 0) {
                Source.remove (draw_file_details_timeout_id);
                draw_file_details_timeout_id = 0;
            }

            if (pending_details_timeout_id > 0) {
                Source.remove (pending_details_timeout_id);
                pending_details_timeout_id = 0;
            }

            if (pending_details != null) {
                pending_details.disconnect (pending_details_ready_id);
                pending_details_ready_id = 0;
                if (destroy_pending) {
                    pending_details.destroy (); // Cancels loading
                }

                pending_details = null;
            }
        }

        /* Set while a folder's column stays open until the selected file's preview is ready */
        private unowned View.Slot? truncate_with_details = null;

        private void show_details (View.DetailsColumn new_details) {
            if (truncate_with_details != null) {
                var slot = truncate_with_details;
                truncate_with_details = null;
                if (slot_list.index (slot) >= 0) {
                    truncate_list_after_slot (slot);
                }
            }

            update_total_width_now (); // The preview is placed from the width after truncating
            var had_details = details is Gtk.Widget;
            if (had_details) {
                details.destroy ();
            }

            details = new_details;
            add_side_widget (details, true, false); // Takes all the space right of the columns
            update_details_position ();
            if (!had_details) {
                // Preview pane not part of slot list so no need to update width
                // but need to scroll according to new available space
                request_swap_scroll ();
            }
        }

        public void clear_file_details () {
            cancel_pending_details ();
            if (details is Gtk.Widget) {
                details.destroy ();
                details = null;
                request_swap_scroll ();
            }
        }

        private const int MIN_DETAILS_WIDTH = 240;
        /* Place the divider between the columns and the preview exactly at the right edge of the
         * last column, so that the preview fills the rest of the width (no blank gap). If the
         * columns do not fit, the preview keeps a minimum width and the columns scroll. */
        private void update_details_position () {
            if (!(details is Gtk.Widget)) {
                return;
            }

            var available = main_paned.get_allocated_width ();
            if (available <= 1) {
                return; // Not allocated yet; called again from size-allocate
            }

            /* Right edge of the last column on screen: if the columns are scrolled, the preview
             * starts there too instead of leaving part of the end gap as an empty column */
            var columns_width = total_width - END_GAP - (int) hadj.get_value ();
            var position = int.max (0, int.min (columns_width, available - MIN_DETAILS_WIDTH));
            if (main_paned.position != position) {
                main_paned.position = position;
            }
        }

        private void reuse_slot (View.Slot slot, GLib.File loc, View.Slot host, bool activate, bool instant_scroll) {
            close_slots_after (slot);
            var file = Files.File.@get (loc);
            if (file != null) {
                host.select_gof_file (file);
            }

            slot.width_set_by_user = false; // The new folder gets its own (saved or default) width
            if (!slot.location.equal (loc)) {
                slot.user_path_change_request (loc, false); // Also updates the path bar
            } else {
                /* The folder shown already (e.g. its parent was clicked again): like Finder, clear
                 * the selection in it, together with the columns and preview that came from it */
                slot.set_all_selected (false);
                clear_file_details ();
                path_changed ();
            }

            update_total_width_now ();
            if (activate) {
                slot.set_active_state (true, true);
            } else {
                if (instant_scroll) {
                    request_swap_scroll ();
                } else {
                    schedule_scroll_to_slot (slot, true);
                }
            }
        }

        /* Closes the columns after @slot without changing the active column */
        private void close_slots_after (View.Slot slot) {
            uint n = slot.slot_number;
            slot_list.@foreach ((s) => {
                if (s.slot_number > n) {
                    disconnect_slot_signals (s);
                    s.close ();
                    keep_drag_source_alive (s);
                }
            });

            slot.colpane.@foreach ((w) => {
                w.destroy ();
            });

            slot_list.nth (n).next = null;
            calculate_total_width ();
        }

        /* A drag started in a column that is now being closed (e.g. a spring-loaded folder or
         * sidebar place opened during the drag) must still be able to supply the dragged files
         * when they are dropped (GTK asks the source again on dropping). So its slot (whose
         * destructor destroys the view) and its view are kept, out of the window, until the
         * drag has ended. */
        private GLib.List<View.Slot> drag_source_slots = null;

        private void keep_drag_source_alive (View.Slot s) {
            unowned var view = s.get_directory_view ();
            if (view == null || !view.is_drag_source) {
                return;
            }

            var parent = view.get_parent () as Gtk.Container;
            if (parent != null) {
                parent.remove (view); // Else destroyed together with its column
            }

            drag_source_slots.prepend (s);
            ulong handler = 0;
            handler = view.notify["is-drag-source"].connect (() => {
                if (!view.is_drag_source) {
                    view.disconnect (handler);
                    Idle.add (() => { // Not while GTK is still emitting drag-end on it
                        drag_source_slots.remove (s); // Slot destructor destroys the view
                        return Source.REMOVE;
                    });
                }
            });
        }

        private void truncate_list_after_slot (View.Slot slot) {
            if (slot_list.length () <= 0) { //Can be assumed to limited in length
                return;
            }

            uint n = slot.slot_number;

            slot_list.@foreach ((s) => {
                if (s.slot_number > n) {
                    disconnect_slot_signals (s);
                    s.close ();
                    keep_drag_source_alive (s);
                }
            });

            ((View.Slot)(slot)).colpane.@foreach ((w) => {
                w.destroy ();
            });

            slot_list.nth (n).next = null;
            calculate_total_width ();
            current_slot = slot;
            slot.active ();
        }

        private void calculate_total_width () {
             // Extra space to allow increasing the size of columns by dragging the edge
             // Also without it, the scrolled window page size increases unnecessarily for non-obvious
             // reasons
            total_width = END_GAP;
            slot_list.@foreach ((slot) => {
                total_width += slot.width;
            });

            this.colpane.width_request = total_width;
            update_details_position ();
        }

        private uint total_width_timeout_id = 0;
        /* @now: apply in the same frame as the column change (else the content is too narrow for a
         * frame and the columns jump) */
        private void update_total_width_now () {
            if (total_width_timeout_id > 0) {
                Source.remove (total_width_timeout_id);
                total_width_timeout_id = 0;
            }

            calculate_total_width ();
            this.colpane.set_size_request (total_width, -1);
        }

        private void update_total_width () {
            if (total_width_timeout_id > 0) {
                return;
            }

            total_width_timeout_id = Timeout.add (30, () => {
                total_width_timeout_id = 0;
                calculate_total_width ();
                this.colpane.set_size_request (total_width, -1);
                return Source.REMOVE;
            });
        }

/*********************/
/** Signal handling **/
/*********************/

        public override void user_path_change_request (GLib.File loc, bool make_root = false) {
            /* Requests from history buttons, pathbar come here with make_root = false.
             * These do not create a new root.
             * Requests from the sidebar have make_root = true
             */
            change_path (loc, make_root);
        }

        private void change_path (GLib.File loc, bool make_root) {
            var first_slot = slot_list.first ().data;
            string root_uri = first_slot.uri;
            string target_uri = loc.get_uri ();
            bool found = false;

            if (!make_root && target_uri.has_prefix (root_uri) && target_uri != root_uri) {
                /* Try to add location relative to each slot in turn, starting at end */
                var copy_slot_list = slot_list.copy ();
                copy_slot_list.reverse ();
                foreach (View.Slot s in copy_slot_list) {
                    if (add_relative_path (s, loc)) {
                        found = true;
                        break;
                    }
                }
            }

            /* If requested location is not a child of any slot, start a new tree */
            if (!found) {
                truncate_list_after_slot (first_slot);
                if (loc.get_uri () != first_slot.uri) {
                    first_slot.user_path_change_request (loc, true);
                    root_location = loc;
                    /* Sidebar requests make_root true - first directory will be selected;
                     * Go_up requests make_root false - previous directory will be selected
                     */
                    if (make_root) {
                        /* Do not select (match behaviour of other views) */
                        first_slot.focus_first_for_empty_selection (false);
                    }
                }
            }
        }

        private bool add_relative_path (View.Slot root, GLib.File loc) {
            if (root.location.get_uri () == loc.get_uri ()) {
                truncate_list_after_slot (root);
                return true;
            }
            string? relative_path = FileUtils.escape_uri (root.location.get_relative_path (loc), false);
            if (relative_path != null && relative_path.length > 0) {
                truncate_list_after_slot (root);
                string [] dirs = relative_path.split (Path.DIR_SEPARATOR_S);
                string last_uri = root.uri;
                if (last_uri.has_suffix (Path.DIR_SEPARATOR_S)) {
                    last_uri = last_uri.slice (0, -1);
                }

                foreach (unowned string d in dirs) {
                    if (d.length > 0) {
                        last_uri = GLib.Path.build_path (Path.DIR_SEPARATOR_S, last_uri, d);
                        var file = GLib.File.new_for_uri (last_uri);
                        var list = new List<GLib.File> ();
                        list.prepend (file);
                        last_slot.select_glib_files (list, file);
                        Thread.usleep (100000);
                        add_location (file, last_slot);

                    }
                }
            } else {
                return false;
            }

            return true;
        }

        private void connect_slot_signals (Slot slot) {
            slot.selection_changed.connect (on_slot_selection_changed);
            slot.frozen_changed.connect (on_slot_frozen_changed);
            slot.active.connect (on_slot_active);
            slot.miller_slot_request.connect (on_miller_slot_request);
            slot.new_container_request.connect (on_new_container_request);
            slot.size_change.connect (update_total_width);
            slot.folder_deleted.connect (on_slot_folder_deleted);
            slot.path_changed.connect (on_slot_path_changed);
            slot.directory_loaded.connect (on_slot_directory_loaded);
            slot.hpane.notify["position"].connect (update_total_width);
            connect_column_resizing (slot);
        }

        /* Finder-style column resizing with the divider on the right of each column:
         * - drag: resize this column only (it keeps that width)
         * - Ctrl- or Alt-drag (Option-drag in Finder): resize all columns; new columns use that width too
         * - double-click: fit the column to its longest name (with Ctrl/Alt: all columns) */
        private unowned View.Slot? resizing_slot = null;
        private bool resizing_all = false;
        private const Gdk.ModifierType RESIZE_ALL_MODIFIERS = Gdk.ModifierType.CONTROL_MASK | Gdk.ModifierType.MOD1_MASK;

        private void connect_column_resizing (View.Slot slot) {
            unowned var hpane = slot.hpane;
            hpane.button_press_event.connect ((event) => {
                if (event.window != hpane.get_handle_window () || event.button != Gdk.BUTTON_PRIMARY) {
                    return Gdk.EVENT_PROPAGATE;
                }

                var all = (event.state & RESIZE_ALL_MODIFIERS) != 0;
                if (event.type == Gdk.EventType.DOUBLE_BUTTON_PRESS) {
                    resizing_slot = null;
                    fit_columns_to_contents (slot, all);
                    return Gdk.EVENT_STOP;
                } else if (event.type == Gdk.EventType.BUTTON_PRESS) {
                    resizing_slot = slot;
                    resizing_all = all;
                }

                return Gdk.EVENT_PROPAGATE;
            });

            hpane.button_release_event.connect ((event) => {
                if (resizing_slot == slot) {
                    resizing_slot = null;
                    if (resizing_all && slot.width_set_by_user) {
                        // Becomes the width of columns opened from now on
                        Files.column_view_settings.set_int (
                            "preferred-column-width", slot.column_width_to_setting (hpane.position)
                        );
                    } else if (slot.width_set_by_user) {
                        slot.save_column_width (hpane.position); // This folder only
                    }
                }

                return Gdk.EVENT_PROPAGATE;
            });

            hpane.notify["position"].connect (() => {
                if (resizing_slot != slot) {
                    return; // Not a user drag of this divider
                }

                slot.width_set_by_user = true;
                if (resizing_all) {
                    var position = hpane.position;
                    slot_list.@foreach ((s) => {
                        if (s != slot && s.hpane.position != position) {
                            s.width_set_by_user = true;
                            s.hpane.position = position;
                        }
                    });
                }
            });
        }

        private void fit_columns_to_contents (View.Slot clicked, bool all) {
            slot_list.@foreach ((s) => {
                if (all || s == clicked) {
                    s.width_set_by_user = true;
                    s.hpane.position = s.fit_to_contents_width ();
                    if (!all) {
                        s.save_column_width (s.hpane.position);
                    }
                }
            });
        }

        private void disconnect_slot_signals (Slot slot) {
            slot.selection_changed.disconnect (on_slot_selection_changed);
            slot.frozen_changed.disconnect (on_slot_frozen_changed);
            slot.active.disconnect (on_slot_active);
            slot.miller_slot_request.disconnect (on_miller_slot_request);
            slot.new_container_request.disconnect (on_new_container_request);
            slot.size_change.disconnect (update_total_width);
            slot.folder_deleted.disconnect (on_slot_folder_deleted);
            slot.path_changed.disconnect (on_slot_path_changed);
            slot.directory_loaded.disconnect (on_slot_directory_loaded);
        }

        private void on_miller_slot_request (View.Slot slot, GLib.File loc, bool make_root) {
            if (make_root) {
                /* Start a new tree with root at loc */
                change_path (loc, true);
            } else {
                /* Just add another column to the end. Opening with the keyboard (Enter) moves into
                 * the new column; a click leaves the focus in the clicked column, like Finder */
                var event = Gtk.get_current_event ();
                var by_key = event != null && event.type == Gdk.EventType.KEY_PRESS;
                add_location (loc, slot, by_key || slot != current_slot);
            }
        }

        private void on_new_container_request (GLib.File loc, Files.OpenFlag flag) {
            new_container_request (loc, flag);
        }

        private void on_slot_path_changed () {
            path_changed ();
        }

        private void on_slot_directory_loaded (Directory dir) {
            directory_loaded (dir);
        }

        private void on_slot_folder_deleted (Slot slot, Files.File file, Directory dir) {
            Slot? next_slot = slot_list.nth_data (slot.slot_number + 1);
            if (next_slot != null && next_slot.directory == dir) {
                truncate_list_after_slot (slot);
            }
        }

        /** Called in response to slot active signal.
         *  Should not be called directly
         **/
        private void on_slot_active (Files.AbstractSlot aslot, bool scroll = true, bool animate = true) {
            View.Slot slot;
            if (!(aslot is View.Slot)) {
                return;
            } else {
                slot = aslot as View.Slot;
            }

            if (scroll) {
                schedule_scroll_to_slot (slot, animate);
            }

            if (this.current_slot != slot) {
                slot_list.@foreach ((s) => {
                    if (s != slot) {
                        s.inactive ();
                    }
                });
                /* Unlike upstream, activating a column keeps the columns after it (Finder: Left returns
                 * to the parent column and the folder just left stays visible). Stale columns are closed
                 * when the selection changes (on_slot_selection_changed) or a new folder opens. */
                current_slot = slot;
            }
            /* Always emit this signal so that UI updates (e.g. pathbar) */
            active ();
            plugins.directory_loaded (this.ctab.window, this, slot.directory.file);
        }

        private void show_hidden_files_changed (bool show_hidden) {
            if (!show_hidden) {
                /* we are hiding hidden files - check whether any slot is a hidden directory */
                int i = -1;
                int hidden = -1;

                slot_list.@foreach ((s) => {
                    i ++;
                    if (s.directory.file.is_hidden && hidden <= 0) {
                        hidden = i;
                    }
                });

                /* Return if no hidden folder found or only first folder hidden */
                if (hidden <= 0) {
                    return;
                }

                /* Remove hidden slots and make the slot before the first hidden slot active */
                View.Slot slot = slot_list.nth_data (hidden - 1);
                truncate_list_after_slot (slot);
                slot.active ();
            }
        }

        public bool on_miller_key_pressed (uint keyval, uint keycode, Gdk.ModifierType state) {
            if ((state & Gtk.accelerator_get_default_mod_mask ()) > 0) {
                return false;
            }

            int current_position = slot_list.index (current_slot);
            if (slot_list.nth_data (current_position).get_directory_view ().renaming) {
                return false;
            }

            View.Slot? to_activate = null;
            var prefs = Files.Preferences.get_default ();

            uint up_key;
            uint down_key;

            // Determine which key is the "drill down" key based on the layout direction
            if (Gtk.StateFlags.DIR_RTL in scrolled_window.get_style_context ().get_state ()) {
                up_key = Gdk.Key.Right;
                down_key = Gdk.Key.Left;
            } else {
                up_key = Gdk.Key.Left;
                down_key = Gdk.Key.Right;
            }

            if (keyval == up_key) {
                if (current_position > 0) {
                    if (prefs.show_file_preview) {
                        clear_file_details ();
                    }

                    /* Like Finder: leave this column without a selection (and so close the columns
                     * after it); the folder it shows stays selected in the previous column */
                    var leaving = current_slot;
                    leaving.set_all_selected (false);
                    if (leaving != last_slot) {
                        truncate_list_after_slot ((View.Slot) leaving);
                    }

                    to_activate = slot_list.nth_data (current_position - 1);
                } else if (current_slot.location.get_parent () != null) {
                    /* In the first column: open the parent folder (which is not shown yet), with the
                     * folder we came from selected, like Backspace */
                    if (prefs.show_file_preview) {
                        clear_file_details ();
                    }

                    ctab.go_up ();
                    return true;
                }

            } else if (keyval == down_key) {
                if (current_slot.get_selected_files () == null) {
                    return true;
                }

                Files.File? selected_file = current_slot.get_selected_files ().data;
                if (selected_file == null) {
                    return true;
                }

                GLib.File current_location = selected_file.location;
                GLib.File? next_location = null;
                if (current_position < slot_list.length () - 1) { //Can be assumed to limited in length
                    next_location = slot_list.nth_data (current_position + 1).location;
                }

                if (next_location != null && next_location.equal (current_location)) {
                    to_activate = slot_list.nth_data (current_position + 1);
                } else if (selected_file.is_folder ()) {
                    // Like Finder: open the folder's column and move straight into it
                    add_location (current_location, current_slot);
                    last_slot.focus_first_for_empty_selection (true);
                    schedule_auto_open (last_slot, null, false);
                    return true;
                }
            } else if (keyval == Gdk.Key.BackSpace) {
                if (current_position > 0) {
                    truncate_list_after_slot (slot_list.nth_data (current_position - 1));
                } else {
                    ctab.go_up ();
                    return true;
                }

                if (prefs.show_file_preview) {
                    clear_file_details ();
                }
            }

            if (to_activate != null) {
                to_activate.active ();
                to_activate.focus_first_for_empty_selection (true); /* Selects as well as focusses */
                if (keyval == down_key) {
                    schedule_auto_open (to_activate, null, false); // Preview the selected folder, like Finder
                }
            }

            return false;
        }

        /* Like Finder: when a single folder gets selected in the active column (e.g. with the arrow
         * keys), show its contents in the next column after a short pause. Mouse clicks open the
         * column immediately on release, so the timeout then finds it already open and does nothing. */
        private uint auto_open_timeout_id = 0;
        private void schedule_auto_open (View.Slot source, GLib.List<Files.File>? files = null, bool check_files = true) {
            if (auto_open_timeout_id > 0) {
                Source.remove (auto_open_timeout_id);
                auto_open_timeout_id = 0;
            }

            if (check_files && (files == null || files.next != null || !files.data.is_folder ())) {
                return;
            }

            auto_open_timeout_id = Timeout.add (AUTO_OPEN_DELAY_MSEC, () => {
                auto_open_timeout_id = 0;
                if (source != current_slot || source.directory == null ||
                    slot_list.index (source) < 0 || source.get_directory_view ().renaming) {

                    return Source.REMOVE;
                }

                // Only if a single folder is (still) selected and its column is not open yet
                unowned var selected = source.get_selected_files ();
                if (selected == null || selected.next != null || !selected.data.is_folder ()) {
                    return Source.REMOVE;
                }

                var folder_location = selected.data.get_target_location ();

                var next_slot = slot_list.nth_data (source.slot_number + 1);
                if (next_slot != null && next_slot.location.equal (folder_location)) {
                    clear_file_details (); // Column already open (e.g. by the click)
                    return Source.REMOVE;
                }

                add_location (folder_location, source, false); // Focus stays in this column
                return Source.REMOVE;
            });
        }

        /* A click first clears the selection and then selects the clicked item. Acting on that
         * momentary empty selection would close the preview or the next column and reopen it, so an
         * empty selection only takes effect if it lasts. */
        private const uint EMPTY_SELECTION_DELAY_MSEC = 150;
        private uint empty_selection_timeout_id = 0;
        private void on_slot_selection_changed (AbstractSlot source, GLib.List<Files.File> files) {
            if (empty_selection_timeout_id > 0) {
                Source.remove (empty_selection_timeout_id);
                empty_selection_timeout_id = 0;
            }

            if (files == null && source == current_slot) {
                empty_selection_timeout_id = Timeout.add (EMPTY_SELECTION_DELAY_MSEC, () => {
                    empty_selection_timeout_id = 0;
                    if (source == current_slot && slot_list.index ((View.Slot) source) >= 0 &&
                        source.get_selected_files () == null) {

                        apply_selection_change (source, null);
                    }

                    return Source.REMOVE;
                });

                selection_changed (files);
                return;
            }

            apply_selection_change (source, files);
            selection_changed (files); // Should we signal changes in non current slot?
        }

        private void apply_selection_change (AbstractSlot source, GLib.List<Files.File>? files) {
            if (source == current_slot && source is View.Slot) {
                var slot = (View.Slot) source;
                /* Like Finder: unless a single folder is selected (whose column opens shortly), the
                 * columns after this one belong to a previous selection and are closed */
                var single_folder = files != null && files.next == null && files.data.is_folder ();
                var single_file = files != null && files.next == null && !single_folder;
                truncate_with_details = null;
                if (!single_folder && slot_list.nth_data (slot.slot_number + 1) != null && !slot.is_frozen) {
                    if (single_file && Files.Preferences.get_default ().show_file_preview) {
                        /* Swap the folder's column for the file's preview in one step (no jump) */
                        truncate_with_details = slot;
                    } else {
                        truncate_list_after_slot (slot);
                    }
                }

                schedule_auto_open (slot, files);
            }

            if (source == current_slot) {
                if (Files.Preferences.get_default ().show_file_preview &&
                    files.length () == 1 && !files.data.is_folder ()) {
                    // Keeps the current preview until the new one replaces it
                    draw_file_details (files.data, current_slot.get_directory_view ());
                } else if (files.length () == 1 && details is Gtk.Widget) {
                    /* A folder: its column replaces the preview in one step when it opens */
                    cancel_pending_details ();
                } else {
                    clear_file_details ();
                }
            }
        }

        private void on_slot_frozen_changed (Slot slot, bool frozen) {
            /* Ensure all slots synchronise the frozen state */

            slot_list.@foreach ((abstract_slot) => {
                var s = abstract_slot as View.Slot;
                if (s != null) {
                    s.frozen_changed.disconnect (on_slot_frozen_changed);
                    s.is_frozen = frozen;
                    s.frozen_changed.connect (on_slot_frozen_changed);
                }
            });
        }


/** Helper functions */

        private bool swap_scroll_pending = false;
        private int64 swap_scroll_deadline = 0;
        private uint swap_scroll_timeout_id = 0;
        /* Scrolls instantly to show the last column once the layout has changed */
        private void request_swap_scroll () {
            if (scroll_to_slot_timeout_id > 0) {
                Source.remove (scroll_to_slot_timeout_id);
                scroll_to_slot_timeout_id = 0;
            }

            swap_scroll_pending = true;
            swap_scroll_deadline = get_monotonic_time () + 500 * 1000;
            if (swap_scroll_timeout_id > 0) {
                Source.remove (swap_scroll_timeout_id);
            }

            // If the layout did not change the adjustment, scroll anyway (still without animation)
            swap_scroll_timeout_id = Timeout.add (100, () => {
                swap_scroll_timeout_id = 0;
                // Not while unrealized (tab in the background or just created): GTK criticals
                if (swap_scroll_pending && last_slot != null && scrolled_window.get_realized ()) {
                    hadj.set_value (scroll_value_for_slot (last_slot));
                }

                return Source.REMOVE;
            });
        }

        /* The scroll position that shows the whole of @slot, moving as little as possible */
        private double scroll_value_for_slot (View.Slot slot) {
            double total_width_before = 0; /* left edge of the slot */
            slot_list.@foreach ((abs) => {
                if (abs.slot_number < slot.slot_number) {
                    total_width_before += abs.width;
                }
            });

            var hadj_value = hadj.get_value ();
            var offset = total_width_before - hadj_value;
            if (offset < 0) {
                hadj_value += offset;
            }

            offset = total_width_before + (double) slot.width - hadj_value - hadj.page_size;
            if (offset > 0) {
                hadj_value += offset;
            }

            return hadj_value.clamp (hadj.lower, double.max (hadj.lower, hadj.upper - hadj.page_size));
        }

        private void schedule_scroll_to_slot (View.Slot slot, bool animate = true) {
            if (scroll_to_slot_timeout_id > 0) {
                GLib.Source.remove (scroll_to_slot_timeout_id);
            }

            scroll_to_slot_timeout_id = GLib.Timeout.add (30, () => {
                /* Wait until slot realized and loaded before scrolling
                 * Cannot accurately scroll until directory finishes loading because width will change
                 * according the length of the longest filename */
                if (!scrolled_window.get_realized () || slot.directory.state != Directory.State.LOADED) {
                    return Source.CONTINUE;
                }

                if (get_animating ()) {
                    cancel_animation ();
                }

                // Calculate position to scroll to
                double total_width_before = 0; /* left edge of active slot */
                slot_list.@foreach ((abs) => {
                    if (abs.slot_number < slot.slot_number) {
                        total_width_before += abs.width;
                    }
                });

                var hadj_value = hadj.get_value ();
                var offset = total_width_before - hadj_value;
                if (offset < 0) { /*scroll until left hand edge of active slot is in view*/
                    hadj_value += offset;
                }

                offset = total_width_before +
                         (double) slot.width -
                         hadj_value -
                         (double) viewport.get_view_window ().get_width ();

                if (offset > 0) { /*scroll  until right hand edge of active slot is in view*/
                    hadj_value += offset;
                }

                // Perform scroll
                if (animate) {
                    smooth_adjustment_to (this.hadj, hadj_value);
                } else { /* On startup we do not want to animate */
                    hadj.set_value (hadj_value);
                }

                scroll_to_slot_timeout_id = 0;
                return Source.REMOVE;
            });
        }

        public override unowned Files.AbstractSlot? get_current_slot () {
            return current_slot;
        }

        public override unowned GLib.List<Files.File>? get_selected_files () {
            return ((View.Slot)(current_slot)).get_selected_files ();
        }

        public override void set_active_state (bool set_active, bool animate = true) {
            if (set_active) {
                current_slot.active (true, animate);
            } else {
                current_slot.inactive ();
            }
        }

        public override string? get_tip_uri () {
            if (slot_list != null &&
                slot_list.last () != null &&
                slot_list.last ().data is Files.AbstractSlot) {

                return slot_list.last ().data.uri;
            } else {
                return null;
            }
        }

        public override string? get_root_uri () {
            return root_location.get_uri ();
        }

        public override void select_glib_files (GLib.List<GLib.File> files, GLib.File? focus_location) {
            current_slot.select_glib_files (files, focus_location);
        }

        public override void focus_first_for_empty_selection (bool select = true) {
            current_slot.focus_first_for_empty_selection (select);
        }

        public override void zoom_in () {
            ((View.Slot)(current_slot)).zoom_in ();
        }

        public override void zoom_out () {
            ((View.Slot)(current_slot)).zoom_out ();
        }

        public override void zoom_normal () {
            ((View.Slot)(current_slot)).zoom_normal ();
        }

        public override void grab_focus () {
            ((View.Slot)(current_slot)).grab_focus ();
        }

        public override void initialize_directory () {
            ((View.Slot)(current_slot)).initialize_directory ();
        }

        public override void reload (bool non_local_only = false) {
            ((View.Slot)(current_slot)).reload (non_local_only);
        }

        public override void close () {
            current_slot = null;

            if (scroll_to_slot_timeout_id > 0) {
                GLib.Source.remove (scroll_to_slot_timeout_id);
            }
            if (total_width_timeout_id > 0) {
                GLib.Source.remove (total_width_timeout_id);
            }
            if (auto_open_timeout_id > 0) {
                GLib.Source.remove (auto_open_timeout_id);
                auto_open_timeout_id = 0;
            }
            if (empty_selection_timeout_id > 0) {
                GLib.Source.remove (empty_selection_timeout_id);
                empty_selection_timeout_id = 0;
            }

            cancel_pending_details ();
            truncate_list_after_slot (slot_list.first ().data);
        }

        public override bool set_all_selected (bool all) {
            return ((View.Slot)(current_slot)).set_all_selected (all);
        }

        public override FileInfo? lookup_file_info (GLib.File loc) {
            return current_slot.lookup_file_info (loc);
        }

        /* Animation functions */

        private uint animation_timeout_source_id = 0;
        private const int64 ANIMATION_DURATION_USEC = 180000;
        private void smooth_adjustment_to (Gtk.Adjustment adj, double final) {
            cancel_animation ();

            var initial = adj.value;
            var to_do = final - initial;
            if (to_do.abs () < 1.0) {
                adj.value = final;
                return;
            }

            var start_time = GLib.get_monotonic_time ();
            var old_adj_value = adj.value;

            /* Time-based ease-out so that the duration does not depend on the scroll distance */
            animation_timeout_source_id = Timeout.add (ANIMATION_RATE_MSEC, () => {
                /* If the user move it at the same time, just stop the animation */
                if (old_adj_value != adj.value) {
                    animation_timeout_source_id = 0;
                    return GLib.Source.REMOVE;
                }

                var progress = (double)(GLib.get_monotonic_time () - start_time) / ANIMATION_DURATION_USEC;
                if (progress >= 1.0) {
                    adj.value = final;
                    animation_timeout_source_id = 0;
                    return GLib.Source.REMOVE;
                }

                adj.value = initial + Math.sin (progress * Math.PI / 2) * to_do;
                old_adj_value = adj.value;
                return GLib.Source.CONTINUE;
            });
        }

        private bool get_animating () {
            return animation_timeout_source_id > 0;
        }

        private void cancel_animation () {
            if (animation_timeout_source_id > 0) {
                Source.remove (animation_timeout_source_id);
                animation_timeout_source_id = 0;
            }
        }
    }
}

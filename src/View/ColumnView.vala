/***
    Copyright (c) 2015-2020 elementary LLC <https://elementary.io>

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

namespace Files {
    public class ColumnView : AbstractTreeView {
        /** Miller View support */
        bool awaiting_double_click = false;
        uint double_click_timeout_id = 0;
        Files.File? pending_folder = null;

        public ColumnView (View.Slot _slot) {
            base (_slot);
            /* We do not need to load the directory - this is done by Miller View*/
            /* We do not need to connect to "row-activated" signal - we handle left-clicks ourselves */
        }

        protected override void set_up_icon_renderer () {
            icon_renderer = new IconRenderer () {
                show_selection_helpers = false
            };
        }

        protected new void on_view_selection_changed () {
            set_active_slot ();
            base.on_view_selection_changed ();
        }

        private void cancel_await_double_click () {
            if (awaiting_double_click) {
                GLib.Source.remove (double_click_timeout_id);
                double_click_timeout_id = 0;
                awaiting_double_click = false;
                is_frozen = false;
            }
        }

        private bool not_double_click () {
            if (double_click_timeout_id != 0) {
                awaiting_double_click = false;
                double_click_timeout_id = 0;
                is_frozen = false;

                if (source_drag_file_list == null && selection_only_contains_folders (get_selected_files ())) {
                    activate_selected_items ();
                }
            }

            return false;
        }

        public override Settings? get_view_settings () {
            return Files.column_view_settings;
        }

        protected override Gtk.Widget? create_view () {
            model.has_child = false;
            base.create_view ();
            tree.show_expanders = false;
            tree.get_style_context ().add_class ("files-column-view");
            return tree as Gtk.Widget;
        }


        protected override bool handle_primary_button_click (
            uint n_press,
            Gdk.ModifierType mods,
            Gtk.TreePath? path
        ) {
            Files.File? file = null;
            Files.File? selected_folder = null;
            Gtk.TreeIter? iter = null;

            if (path != null) {
                model.get_iter (out iter, path);
            }

            if (iter != null) {
                model.@get (iter, ListModel.ColumnID.FILE_COLUMN, out file, -1);
            }

            if (file == null) {
                return base.handle_primary_button_click (n_press, mods, path);
            }

            if (!file.is_folder ()) {
                var result = false;
                var prefs = Files.Preferences.get_default ();
                if (n_press == 1) {
                    /* Ignore second GDK_BUTTON_PRESS event of double-click */
                    if (awaiting_double_click) {
                        result = true;
                    } else {
                        /*  ... store clicked folder and start double-click timeout */
                        awaiting_double_click = true;
                        double_click_timeout_id = GLib.Timeout.add (300, () => {
                            not_double_click ();
                            return GLib.Source.REMOVE;
                        });
                    }
                } else if (n_press == 2) {
                    cancel_await_double_click ();
                    if (prefs.show_file_preview) {
                        var slot = (View.Miller)base.slot.ctab.get_view ();
                        slot.clear_file_details ();
                    }

                    return base.handle_primary_button_click (n_press, mods, path);
                }

                return result;
            }

            selected_folder = file;
            bool result = false;
            if (n_press == 1) {
                /* Show the folder in the next column as soon as the button is released (see
                 * on_view_button_release_event). Like Finder, this happens on a single click
                 * whatever the "single click selects" setting, because showing the next column
                 * is a preview rather than opening the folder. A following double-click still
                 * makes the folder the root (n_press == 2 below).
                 * Previously the folder only opened after a 300ms double-click timeout, and
                 * with "single click selects" on, only on a second click. */
                cancel_await_double_click ();
                pending_folder = file;
                should_activate = false;
                return false; // Allow drag'n'drop
            } else if (n_press == 2) {
                should_activate = false;
                pending_folder = null;
                cancel_await_double_click ();

                if (selected_folder != null) {
                    load_root_location (selected_folder.get_target_location ());
                }

                result = true;
            }

            return result;
        }

        protected override bool single_click_opens_folder (Gtk.TreePath? path) {
            var file = path != null ? model.file_for_path (path) : null;
            return file != null && file.is_folder ();
        }

        protected override void on_view_button_release_event (int n_press, double x, double y) {
            var folder = pending_folder;
            var path = click_path;
            pending_folder = null;
            // Pointer did not move far enough to start a drag
            bool clicked = !Gtk.drag_check_threshold (scrolled_window.get_child (), (int)drag_x, (int)drag_y, (int)x, (int)y);

            base.on_view_button_release_event (n_press, x, y);

            if (folder == null || !clicked || path == null || renaming) {
                return;
            }

            // Leave only the clicked folder selected so that only it is shown in the next column
            unselect_all ();
            select_path (path, true);
            /* Need Idle else can crash with rapid clicking (avoid nested signals) */
            Idle.add (() => {
                if (!closed && !is_frozen) {
                    load_location (folder.get_target_location ());
                }

                return GLib.Source.REMOVE;
            });
        }

        protected override bool handle_default_button_click () {
            cancel_await_double_click ();
            return base.handle_default_button_click ();
        }

        public override void cancel () {
            base.cancel ();
            cancel_await_double_click ();
        }
    }
}

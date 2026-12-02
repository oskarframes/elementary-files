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
    public class Slot : Files.AbstractSlot {
        public unowned View.ViewContainer ctab { get; construct; }
        public ViewMode mode { get; construct; }

        /* Set when the user resized this column by dragging its divider; the column then keeps
         * its width (e.g. when the folder reloads) instead of returning to the default width */
        public bool width_set_by_user = false;

        /* Like Finder, a column the user resized keeps its width when the folder is shown again */
        private const string COLUMN_WIDTH_KEY = "metadata::files-column-width";
        private int saved_column_width () {
            try {
                var info = location.query_info (COLUMN_WIDTH_KEY, FileQueryInfoFlags.NONE);
                var saved = info.get_attribute_string (COLUMN_WIDTH_KEY);
                if (saved != null) {
                    return int.parse (saved).clamp (120, 1200);
                }
            } catch (Error e) {} // No metadata here (e.g. some remote locations)

            return 0;
        }

        public void save_column_width (int column_width) {
            var info = new FileInfo ();
            info.set_attribute_string (COLUMN_WIDTH_KEY, column_width.to_string ());
            location.set_attributes_async.begin (info, FileQueryInfoFlags.NONE, Priority.LOW, null, (obj, res) => {
                try {
                    FileInfo unused;
                    ((GLib.File) obj).set_attributes_async.end (res, out unused);
                } catch (Error e) {
                    debug ("Cannot save the column width of %s: %s", location.get_uri (), e.message);
                }
            });
        }
        private const int COLUMN_EXTRA_WIDTH = 64; // Icon padding and right margin
        private const int MIN_FIT_WIDTH = 120;
        private const int MAX_FIT_WIDTH = 640;
        private Files.AbstractDirectoryView? dir_view = null;
        private uint reload_timeout_id = 0;
        private uint path_change_timeout_id = 0;
        private bool original_reload_request = false;

        private const string EMPTY_MESSAGE = _("This Folder does not contain any files");
        private const string EMPTY_TRASH_MESSAGE = _("Trash does not contain any files");
        private const string EMPTY_RECENT_MESSAGE = _("There Are No Recent Files");
        private const string DENIED_MESSAGE = _("Access Denied");

        public bool is_active {get; protected set;}
        public int displayed_files_count {
            get {
                if (directory != null && directory.state == Directory.State.LOADED) {
                    return (int)(directory.displayed_files_count);
                }

                return -1;
            }
        }

        public unowned View.Window? window {
            get { return ctab.window; }
        }

        public override bool is_frozen {
            set {
                dir_view.is_frozen = value;
                frozen_changed (value);
            }

            get {
                return dir_view == null || dir_view.is_frozen;
            }
        }

        public override bool locked_focus {
            get {
                return dir_view.renaming;
            }
        }

        public signal void frozen_changed (bool freeze);
        public signal void folder_deleted (Files.File file, Directory parent);

        /* Support for multi-slot view (Miller)*/
        public Gtk.Box colpane;
        public Gtk.Paned hpane;
        public signal void miller_slot_request (GLib.File file, bool make_root);
        public signal void size_change ();

        public Slot (GLib.File _location, View.ViewContainer _ctab, ViewMode _mode) {
            Object (
                ctab: _ctab,
                mode: _mode,
                location: _location
            );
        }

        construct {
            switch (mode) {
                case ViewMode.MILLER_COLUMNS:
                    dir_view = new Files.ColumnView (this);
                    break;

                case ViewMode.LIST:;
                    dir_view = new Files.ListView (this);
                    break;

                case ViewMode.ICON:
                    dir_view = new Files.IconView (this);
                    break;

                default:
                    break;
            }

            /* Miller View creates its own overlay and handles packing of the directory view */
            if (mode != ViewMode.MILLER_COLUMNS) {
                add_overlay_widget (dir_view);
            }

            connect_dir_signals ();
            connect_dir_view_signals ();
            connect_slot_signals ();

            is_active = false;
            is_frozen = true;
            width = default_column_width ();
        }

        ~Slot () {
            debug ("Slot %i destruct", slot_number);
            // Ensure dir view does not redraw with invalid slot, causing a crash
            dir_view.destroy ();
        }

        private void connect_slot_signals () {
            active.connect (() => {
                if (is_active) {
                    return;
                }

                is_active = true;
                dir_view.grab_focus ();
            });

            inactive.connect (() => {
                is_active = false;
            });

            folder_deleted.connect ((file, dir) => {
                if (window != null) {
                    ((Files.Application)(window.application)).folder_deleted (file.location);
                }
            });
        }

        private void connect_dir_view_signals () {
            dir_view.path_change_request.connect (on_dir_view_path_change_request);
            dir_view.size_allocate.connect (on_dir_view_size_allocate);
            dir_view.selection_changed.connect (on_dir_view_selection_changed);
        }

        private void disconnect_dir_view_signals () {
            dir_view.path_change_request.disconnect (on_dir_view_path_change_request);
            dir_view.size_allocate.disconnect (on_dir_view_size_allocate);
            dir_view.selection_changed.disconnect (on_dir_view_selection_changed);
        }

        private void on_dir_view_size_allocate (Gtk.Allocation alloc) {
            width = alloc.width;
        }

        private void on_dir_view_selection_changed (GLib.List<Files.File> files) {
            selection_changed (files);
        }

        private void connect_dir_signals () {
            directory.done_loading.connect (on_directory_done_loading);
            directory.need_reload.connect (on_directory_need_reload);
        }

        private void disconnect_dir_signals () {
            directory.done_loading.disconnect (on_directory_done_loading);
            directory.need_reload.disconnect (on_directory_need_reload);
        }

        private void on_directory_done_loading (Directory dir) {
            directory_loaded (dir);

            /*  Column View requires slots to determine their own width (other views' width determined by Window */
            if (mode == ViewMode.MILLER_COLUMNS) {
                /* Like Finder, all columns have the same width (also empty ones) unless the user
                 * resized this one */
                if (!width_set_by_user) {
                    var saved = saved_column_width ();
                    width_set_by_user = saved > 0;
                    width = saved > 0 ? saved : default_column_width ();
                }

                size_change ();
                hpane.set_position (width);
                colpane.show_all ();

                if (colpane.get_realized ()) {
                    colpane.queue_draw ();
                }
            }

            is_frozen = false;
        }

        private void on_directory_need_reload (Directory dir, bool original_request) {
            if (!is_frozen) {
                ctab.prepare_reload (); // Save selection
                dir_view.prepare_reload (dir); /* clear model but do not change directory */
                /* view and slot are unfrozen when done loading signal received */
                is_frozen = true;
                path_changed ();
                /* if original_request false, leave original_load_request as it is (it may already be true
                 * if reloading in response to reload button press). */
                if (original_request) {
                    original_reload_request = true;
                }
                /* Only need to initialise directory once - the slot that originally received the
                 * reload request does this */
                if (original_reload_request) {
                    schedule_reload ();
                    original_reload_request = false;
                }
            }
        }

        private void schedule_reload () {
            /* Allow time for other slots showing this directory to prepare for reload.
             * Also a delay is needed when a mount is added and trash reloads. */
            if (reload_timeout_id > 0) {
                warning ("Path change request received too rapidly");
                return;
            }

            reload_timeout_id = Timeout.add (100, () => {
                directory.reload ();
                reload_timeout_id = 0;
                return GLib.Source.REMOVE;
            });
        }

        private void on_dir_view_path_change_request (GLib.File loc, Files.OpenFlag flag, bool make_root) {
            if (flag == 0) { /* make view in existing container */
                if (mode == ViewMode.MILLER_COLUMNS) {
                    miller_slot_request (loc, make_root); /* signal to parent MillerView */
                } else {
                    user_path_change_request (loc, make_root); /* Handle ourselves */
                }
            } else {
                new_container_request (loc, flag);
            }
        }

        public override void user_path_change_request (GLib.File loc, bool make_root = true) {
        /** Only this function must be used to change or reload the path **/
            var old_dir = directory;
            if (directory != null) {
                disconnect_dir_signals ();
            }

            location = loc;
            connect_dir_signals ();
            path_changed ();
            /* ViewContainer listens to this signal takes care of updating appearance */
            dir_view.change_directory (old_dir, directory);
            initialize_directory ();
        }

        public override void initialize_directory () {
            if (directory.is_loading ()) {
                /* This can happen when restoring duplicate tabs */
                debug ("Slot.initialize_directory () called when directory already loading - ignoring");
                return;
            }
            /* view and slot are unfrozen when done loading signal received */
            is_frozen = true;
            directory.init ();
        }

        public override void reload (bool non_local_only = false) {
            if (!non_local_only || !directory.is_local) {
                original_reload_request = true;
                /* Propagate reload signal to any other slot showing this directory indicating it is not
                 * the original signal */
                directory.need_reload (false);
            }
        }

        public override bool set_all_selected (bool select_all) {
            if (dir_view != null) {
                if (select_all) {
                    dir_view.select_all ();
                } else {
                    dir_view.unselect_all ();
                }
                return true;
            } else {
                return false;
            }
        }

        public override unowned GLib.List<Files.File>? get_selected_files () {
            if (dir_view != null) {
                return dir_view.get_selected_files ();
            } else {
                return null;
            }
        }

        public override void select_glib_files (GLib.List<GLib.File> files, GLib.File? focus_location) {
            if (dir_view != null) {
                dir_view.select_glib_files_when_thawed (files, focus_location);
            }
        }

        public void select_gof_file (Files.File gof) {
            if (dir_view != null) {
                dir_view.select_gof_file (gof);
            }
        }

        public override void focus_first_for_empty_selection (bool select = true) {
            if (dir_view != null) {
                dir_view.focus_first_for_empty_selection (select);
            }
        }

        public override void set_active_state (bool set_active, bool animate = true) {
            if (set_active) {
                active (true, animate);
            } else {
                inactive ();
            }
        }

        public override unowned Files.AbstractSlot? get_current_slot () {
            return this as Files.AbstractSlot;
        }

        public unowned Files.AbstractDirectoryView? get_directory_view () {
            return dir_view;
        }

        public override void grab_focus () {
            if (dir_view != null) {
                dir_view.grab_focus ();
            }
        }

        public override void zoom_in () {
            if (dir_view != null) {
                dir_view.zoom_in ();
            }
        }

        public override void zoom_out () {
            if (dir_view != null) {
                dir_view.zoom_out ();
            }
        }

        public override void zoom_normal () {
            if (dir_view != null) {
                dir_view.zoom_normal ();
            }
        }

        public override void close () {
            debug ("SLOT close %s", uri);
            cancel_timeouts ();

            if (directory != null) {
                directory.cancel ();
                disconnect_dir_signals ();
            }

            if (dir_view != null) {
                dir_view.close ();
                disconnect_dir_view_signals ();
            }
        }

        public void refresh_files () {
            if (directory != null) {
                directory.update_files ();
            }
        }

        public override FileInfo? lookup_file_info (GLib.File loc) {
            Files.File? gof = directory.file_hash_lookup_location (loc);
            if (gof != null) {
                return gof.info;
            } else {
                return null;
            }
        }

        private void cancel_timeouts () {
            cancel_timeout (ref reload_timeout_id);
            cancel_timeout (ref path_change_timeout_id);
        }

        private void cancel_timeout (ref uint id) {
            if (id > 0) {
                Source.remove (id);
                id = 0;
            }
        }

        /* Width of a column that has not been resized by the user. The setting holds the width
         * available for the name; Ctrl/Alt-dragging a divider changes it (see Miller) */
        public int default_column_width () {
            var name_width = Files.column_view_settings.get_int ("preferred-column-width");
            return name_width + dir_view.icon_size + COLUMN_EXTRA_WIDTH;
        }

        /* The setting value that makes default_column_width () return @column_width */
        public int column_width_to_setting (int column_width) {
            return int.max (MIN_FIT_WIDTH, column_width - dir_view.icon_size - COLUMN_EXTRA_WIDTH);
        }

        /* Width at which the longest visible file name fits without being ellipsized */
        public int fit_to_contents_width () {
            var show_hidden = Files.Preferences.get_default ().show_hidden_files;
            var layout = dir_view.create_pango_layout (null);
            int max_text_width = 0;
            foreach (unowned Files.File file in directory.get_files ()) {
                if (file.is_hidden && !show_hidden) {
                    continue;
                }

                int text_width, text_height;
                layout.set_text (file.get_display_name (), -1);
                layout.get_pixel_size (out text_width, out text_height);
                max_text_width = int.max (max_text_width, text_width);
            }

            if (max_text_width == 0) {
                return default_column_width ();
            }

            return (max_text_width + dir_view.icon_size + COLUMN_EXTRA_WIDTH).clamp (MIN_FIT_WIDTH, MAX_FIT_WIDTH);
        }

        public string get_empty_message () {
            string msg = EMPTY_MESSAGE;
            if (directory.is_recent) {
                msg = EMPTY_RECENT_MESSAGE;
            } else if (directory.is_trash && (uri == Files.TRASH_URI + Path.DIR_SEPARATOR_S)) {
                msg = EMPTY_TRASH_MESSAGE;
            } else if (directory.permission_denied) {
                msg = DENIED_MESSAGE;
            }

            return msg;
        }
    }
}

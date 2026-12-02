/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Integration with the Ubuntu / GNOME desktop: Quick Look (GNOME Sushi), the default terminal,
 * a list of starred files and full-text search in the desktop's file index (Tracker).
 */

namespace Files {
    /* Space-bar preview with GNOME's previewer (package "gnome-sushi"), as used by Nautilus.
     * Without the previewer the callers fall back to their previous behaviour. */
    public class QuickLook : Object {
        private const string BUS_NAME = "org.gnome.NautilusPreviewer";
        private const string OBJECT_PATH = "/org/gnome/NautilusPreviewer";
        private const string INTERFACE = "org.gnome.NautilusPreviewer2";

        private static QuickLook? instance = null;
        public static QuickLook get_default () {
            if (instance == null) {
                instance = new QuickLook ();
            }

            return instance;
        }

        /* Emitted when the arrow keys are pressed in the preview window: the file manager should
         * move its selection, and the preview then follows the selection */
        public signal void selection_event (Gtk.DirectionType direction);

        public bool visible { get; private set; default = false; }
        private bool? available = null;
        private DBusConnection? bus = null;

        construct {
            try {
                bus = Bus.get_sync (BusType.SESSION);
            } catch (Error e) {
                warning ("Quick Look: no session bus: %s", e.message);
                return;
            }

            bus.signal_subscribe (
                null, INTERFACE, "SelectionEvent", OBJECT_PATH, null, DBusSignalFlags.NONE, // Sent from its unique name
                (conn, sender, path, iface, name, parameters) => {
                    /* Declared as uint16 but sent as uint32 by Sushi 46: accept both */
                    var value = parameters.get_child_value (0);
                    uint direction;
                    if (value.is_of_type (VariantType.UINT32)) {
                        direction = value.get_uint32 ();
                    } else if (value.is_of_type (VariantType.UINT16)) {
                        direction = value.get_uint16 ();
                    } else {
                        return;
                    }

                    selection_event ((Gtk.DirectionType) direction);
                }
            );

            bus.signal_subscribe (
                null, "org.freedesktop.DBus.Properties", "PropertiesChanged", OBJECT_PATH,
                null, DBusSignalFlags.NONE,
                (conn, sender, path, iface, name, parameters) => {
                    var changed = parameters.get_child_value (1);
                    var vis = changed.lookup_value ("Visible", VariantType.BOOLEAN);
                    if (vis != null) {
                        visible = vis.get_boolean ();
                    }
                }
            );
        }

        /* Whether the previewer is installed (can be started on demand) or already running */
        public bool is_available () {
            if (available == null && bus != null) {
                available = false;
                try {
                    var reply = bus.call_sync (
                        "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                        "ListActivatableNames", null, new VariantType ("(as)"), DBusCallFlags.NONE, 1000
                    );
                    foreach (var name in reply.get_child_value (0).get_strv ()) {
                        if (name == BUS_NAME) {
                            available = true;
                            break;
                        }
                    }
                } catch (Error e) {
                    warning ("Quick Look: %s", e.message);
                }
            }

            return available == true;
        }

        /* The previewer opens its window over ours, so it needs our window's handle */
        private unowned Gdk.Window? exported_window = null;
        private string exported_handle = "";
        private async string window_handle (Gtk.Widget widget) {
            var window = widget.get_toplevel ().get_window ();
            if (window == null) {
                return "";
            }

            if (window is Gdk.X11.Window) {
                return "x11:%x".printf ((uint) ((Gdk.X11.Window) window).get_xid ());
            }

            if (window is Gdk.Wayland.Window) {
                if (window != exported_window) { // An export stays valid while the window exists
                    var handle = "";
                    var exported = ((Gdk.Wayland.Window) window).export_handle ((w, h) => {
                        handle = h;
                        window_handle.callback ();
                    });
                    if (!exported) {
                        return "";
                    }

                    yield;
                    exported_window = window;
                    exported_handle = "wayland:" + handle;
                }

                return exported_handle;
            }

            return "";
        }

        /* Shows @file over the window of @widget; with @toggle a second request for the shown
         * file closes the preview */
        public void show_file (Files.File file, bool toggle, Gtk.Widget widget) {
            if (!is_available ()) {
                return;
            }

            var uri = file.get_display_target_uri (); // The real file for Recent and Trash entries
            window_handle.begin (widget, (obj, res) => {
                call_show_file (uri, window_handle.end (res), toggle);
            });
        }

        private void call_show_file (string uri, string handle, bool toggle) {
            bus.call.begin (
                BUS_NAME, OBJECT_PATH, INTERFACE, "ShowFile",
                new Variant ("(ssb)", uri, handle, toggle), null, DBusCallFlags.NONE, -1, null,
                (obj, res) => {
                    try {
                        bus.call.end (res);
                        visible = true;
                    } catch (Error e) {
                        warning ("Quick Look: could not show %s: %s", uri, e.message);
                    }
                }
            );
        }

        /* While the preview is shown it follows the selection. Sushi announces when it is shown or
         * closed (asking it for the property fails in Sushi 46). */
        public void follow (Files.File file, Gtk.Widget widget) {
            if (visible) {
                show_file (file, false, widget);
            }
        }

        public void close () {
            if (!visible || bus == null) {
                return;
            }

            bus.call.begin (
                BUS_NAME, OBJECT_PATH, INTERFACE, "Close", null, null, DBusCallFlags.NONE, -1, null
            );
            visible = false;
        }
    }

    /* "Open in Terminal" with the desktop's default terminal (on Ubuntu: GNOME Terminal) */
    namespace Terminal {
        const string[] CANDIDATES = { "xdg-terminal-exec", "x-terminal-emulator", "gnome-terminal", "ptyxis", "kgx" };

        public bool is_available () {
            foreach (var candidate in CANDIDATES) {
                if (Environment.find_program_in_path (candidate) != null) {
                    return true;
                }
            }

            return false;
        }

        public void open_in (GLib.File folder) {
            var path = folder.get_path ();
            if (path == null) {
                warning ("Open in Terminal: %s is not a local folder", folder.get_uri ());
                return;
            }

            foreach (var candidate in CANDIDATES) {
                var program = Environment.find_program_in_path (candidate);
                if (program == null) {
                    continue;
                }

                try {
                    // The terminal starts in its working directory
                    Process.spawn_async (path, { program }, null, SpawnFlags.SEARCH_PATH, null, null);
                    return;
                } catch (SpawnError e) {
                    warning ("Open in Terminal: could not start %s: %s", program, e.message);
                }
            }
        }
    }

    /* Starred files are kept as symbolic links in a folder, so that the Starred place in the
     * sidebar is an ordinary folder that can be browsed, searched and sorted. Removing a link
     * there unstars the file; the file itself is never touched. */
    public class StarredFiles : Object {
        private static StarredFiles? instance = null;
        public static StarredFiles get_default () {
            if (instance == null) {
                instance = new StarredFiles ();
            }

            return instance;
        }

        public signal void changed ();

        public GLib.File folder { get; private set; }
        private HashTable<string, string> link_for_target; // target path -> link path
        private FileMonitor? monitor = null;

        construct {
            folder = GLib.File.new_for_path (
                Path.build_filename (Environment.get_user_data_dir (), "io.elementary.files", "Starred")
            );
            link_for_target = new HashTable<string, string> (str_hash, str_equal);
            try {
                folder.make_directory_with_parents ();
            } catch (Error e) {
                if (!(e is IOError.EXISTS)) {
                    warning ("Starred: cannot create %s: %s", folder.get_path (), e.message);
                }
            }

            reload ();
            try {
                monitor = folder.monitor_directory (FileMonitorFlags.NONE);
                monitor.changed.connect (() => {
                    reload ();
                    changed ();
                });
            } catch (Error e) {
                warning ("Starred: cannot monitor %s: %s", folder.get_path (), e.message);
            }
        }

        public string uri {
            owned get {
                return folder.get_uri ();
            }
        }

        public bool is_starred_folder (GLib.File? location) {
            return location != null && location.equal (folder);
        }

        private void reload () {
            link_for_target.remove_all ();
            try {
                var enumerator = folder.enumerate_children (
                    FileAttribute.STANDARD_NAME + "," + FileAttribute.STANDARD_SYMLINK_TARGET,
                    FileQueryInfoFlags.NOFOLLOW_SYMLINKS
                );
                FileInfo? info;
                while ((info = enumerator.next_file ()) != null) {
                    var target = info.get_symlink_target ();
                    if (target != null) {
                        link_for_target.insert (target, folder.get_child (info.get_name ()).get_path ());
                    }
                }
            } catch (Error e) {
                warning ("Starred: cannot read %s: %s", folder.get_path (), e.message);
            }
        }

        /* The local file a Files.File stands for (links in the Starred folder resolve to their target) */
        private string? target_path (Files.File file) {
            var location = file.location;
            var parent = location.get_parent ();
            if (parent != null && parent.equal (folder)) {
                try {
                    var info = location.query_info (
                        FileAttribute.STANDARD_SYMLINK_TARGET, FileQueryInfoFlags.NOFOLLOW_SYMLINKS
                    );
                    return info.get_symlink_target ();
                } catch (Error e) {
                    return null;
                }
            }

            var target_uri = file.get_display_target_uri ();
            var target = target_uri != null ? GLib.File.new_for_uri (target_uri) : location;
            return target.get_path ();
        }

        public bool can_star (Files.File file) {
            return target_path (file) != null;
        }

        public bool is_starred (Files.File file) {
            var path = target_path (file);
            return path != null && path in link_for_target;
        }

        public void star (Files.File file) {
            var path = target_path (file);
            if (path == null || path in link_for_target) {
                return;
            }

            var basename = Path.get_basename (path);
            var link = folder.get_child (basename);
            for (int i = 2; link.query_exists (); i++) { // Same name starred from another folder
                link = folder.get_child ("%s (%d)".printf (basename, i));
            }

            try {
                link.make_symbolic_link (path);
                link_for_target.insert (path, link.get_path ());
                changed ();
            } catch (Error e) {
                warning ("Starred: cannot star %s: %s", path, e.message);
            }
        }

        public void unstar (Files.File file) {
            var path = target_path (file);
            if (path == null) {
                return;
            }

            var link_path = link_for_target.lookup (path);
            if (link_path == null) {
                return;
            }

            try {
                GLib.File.new_for_path (link_path).delete ();
                link_for_target.remove (path);
                changed ();
            } catch (Error e) {
                warning ("Starred: cannot unstar %s: %s", path, e.message);
            }
        }
    }

    /* Full-text search in the index that GNOME keeps of the user's files (Tracker 3, as used by
     * Nautilus and the Activities search). Only reads the index; nothing is indexed by Files. */
    namespace ContentSearch {
        const string TRACKER_BUS = "org.freedesktop.Tracker3.Miner.Files";
        const string QUERY = "SELECT ?url WHERE { ?c fts:match ~term ; nie:isStoredAs ?f . " +
                             "?f nie:url ?url . FILTER (STRSTARTS (?url, ~root)) } LIMIT %d";

        /* Turns the typed text into a prefix query: words of letters and digits, the last one
         * also matching longer words ("glac" finds "glacier"). Null if nothing searchable is left. */
        private string? fts_term (string text) {
            string[] words = {};
            var word = new StringBuilder ();
            unichar c;
            for (int i = 0; text.get_next_char (ref i, out c);) {
                if (c.isalnum ()) {
                    word.append_unichar (c);
                } else if (word.len > 0) {
                    words += word.str;
                    word.truncate ();
                }
            }

            if (word.len > 0) {
                words += word.str;
            }

            if (words.length == 0) {
                return null;
            }

            return string.joinv (" ", words) + "*";
        }

        /* Files below @root whose text contains @text, at most @limit (blocking: call from a thread) */
        public GLib.List<GLib.File> find_sync (string text, GLib.File root, int limit, Cancellable? cancellable) {
            var found = new GLib.List<GLib.File> ();
            var term = fts_term (text);
            if (term == null || !root.has_uri_scheme ("file") || (cancellable != null && cancellable.is_cancelled ())) {
                return found;
            }

            var root_uri = root.get_uri ();
            if (!root_uri.has_suffix ("/")) {
                root_uri += "/";
            }

            int[] fds = new int[2];
            try {
                GLib.Unix.open_pipe (fds, 1 /* FD_CLOEXEC */);
            } catch (Error e) {
                warning ("Content search: %s", e.message);
                return found;
            }

            var input = new UnixInputStream (fds[0], true);
            try {
                var bus = Bus.get_sync (BusType.SESSION, cancellable);
                var fd_list = new UnixFDList ();
                var handle = fd_list.append (fds[1]);
                GLib.FileUtils.close (fds[1]); // The list holds its own copy

                var arguments = new VariantBuilder (new VariantType ("a{sv}"));
                arguments.add ("{sv}", "term", new Variant.string (term));
                arguments.add ("{sv}", "root", new Variant.string (root_uri));
                var parameters = new Variant.tuple ({
                    new Variant.string (QUERY.printf (limit)), new Variant.handle (handle), arguments.end ()
                });

                bus.call_with_unix_fd_list_sync (
                    TRACKER_BUS, "/org/freedesktop/Tracker3/Endpoint", "org.freedesktop.Tracker3.Endpoint",
                    "Query", parameters, new VariantType ("(as)"), DBusCallFlags.NO_AUTO_START, 5000,
                    fd_list, null, cancellable
                );

                /* The results arrive through the pipe; the end is only reached once our copy of
                 * the writing end is closed too */
                foreach (var fd in fd_list.steal_fds ()) {
                    GLib.FileUtils.close (fd);
                }

                read_rows (input, ref found, cancellable);
            } catch (Error e) {
                if (!(e is IOError.CANCELLED)) {
                    debug ("Content search not available: %s", e.message);
                }
            }

            found.reverse ();
            return found;
        }

        /* Each row: column count, the column types, the end offset of each value, then the values
         * as NUL-terminated strings (all numbers 32 bit, host byte order) */
        private void read_rows (InputStream input, ref GLib.List<GLib.File> found, Cancellable? cancellable) throws Error {
            var data = new DataInputStream (input) {
                byte_order = DataStreamByteOrder.HOST_ENDIAN
            };

            while (true) {
                int32 n_columns;
                try {
                    n_columns = data.read_int32 (cancellable);
                } catch (IOError.FAILED e) {
                    return; // End of the results
                }

                if (n_columns < 1 || n_columns > 64) {
                    return;
                }

                for (int i = 0; i < n_columns; i++) {
                    data.read_int32 (cancellable); // Type
                }

                int32 end = 0;
                for (int i = 0; i < n_columns; i++) {
                    end = data.read_int32 (cancellable);
                }

                var bytes = new uint8[end + 1];
                size_t n_read;
                data.read_all (bytes, out n_read, cancellable);
                if (n_read < bytes.length) {
                    return;
                }

                var url = (string) bytes; // First column, up to its NUL
                if (url.has_prefix ("file://")) {
                    found.prepend (GLib.File.new_for_uri (url));
                }
            }
        }
    }
}

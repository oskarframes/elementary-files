/*
 * SPDX-License-Identifier: GPL-2.0+
 * SPDX-FileCopyrightText: 2020-2023 elementary, Inc. (https://elementary.io)
 *
 * Authors : Jeremy Wootten <jeremywootten@gmail.com>
 */


public class Sidebar.SidebarWindow : Gtk.Box, Files.SidebarInterface {
    private static Settings app_preferences;

    private Gtk.ScrolledWindow scrolled_window;
    private BookmarkListBox bookmark_listbox;
    private DeviceListBox device_listbox;
    private NetworkListBox network_listbox;

    private string selected_uri = "";
    private bool loading = false;
    public bool ejecting_or_unmounting = false;

    public new bool has_focus {
        get {
            return bookmark_listbox.has_focus;
        }
    }

    static construct {
        app_preferences = new Settings ("io.elementary.files.preferences");
    }

    construct {
        /* A place is highlighted only after it was clicked in the sidebar,
         * and only while that place is shown. Navigating through folders never highlights one */
        path_change_request.connect ((uri, flag) => {
            if (flag == Files.OpenFlag.DEFAULT) {
                clicked_uri = uri;
            }
        });

        bookmark_listbox = new BookmarkListBox (this);
        device_listbox = new DeviceListBox (this);
        network_listbox = new NetworkListBox (this);

        /* Nautilus-style flat list: no collapsible section headers, just a separator between
         * places/bookmarks and devices. Network shares follow the devices, and the
         * "Other Locations" row (network browsing, Connect to Server) comes last. */
        var bookmarklists_box = new Gtk.Box (VERTICAL, 0) {
            vexpand = true,
            margin_top = 6,
            margin_bottom = 6
        };
        bookmarklists_box.add (bookmark_listbox);
        bookmarklists_box.add (new Gtk.Separator (HORIZONTAL));
        bookmarklists_box.add (device_listbox);
        bookmarklists_box.add (network_listbox);

        scrolled_window = new Gtk.ScrolledWindow (null, null) {
            child = bookmarklists_box,
            hscrollbar_policy = Gtk.PolicyType.NEVER,
            vexpand = true
        };

        orientation = Gtk.Orientation.VERTICAL;

        width_request = app_preferences.get_int ("minimum-sidebar-width");
        get_style_context ().add_class (Gtk.STYLE_CLASS_SIDEBAR);
        get_style_context ().add_class ("navigation-sidebar");
        add (scrolled_window);

        plugins.sidebar_loaded (this);

        reload ();

        show_all ();
    }

    private void refresh (bool bookmarks = true, bool devices = true, bool network = true) {
        //Do not refresh if already refreshing or if will be reloaded anyway
        if (loading || reload_timeout_id > 0) {
            return;
        }

        loading = true;

        if (bookmarks) {
            bookmark_listbox.refresh ();
        }

        if (devices) {
            device_listbox.refresh ();
        }

        if (network) {
            network_listbox.refresh ();
        }

        loading = false;
    }

    /* SidebarInterface */
    public uint32 add_plugin_item (Files.SidebarPluginItem plugin_item, Files.PlaceType category) {
        uint32 id = 0;
        switch (category) {
            case Files.PlaceType.BOOKMARKS_CATEGORY:
                id = bookmark_listbox.add_plugin_item (plugin_item);
                break;

            case Files.PlaceType.STORAGE_CATEGORY:
                id = device_listbox.add_plugin_item (plugin_item);
                break;

            case Files.PlaceType.NETWORK_CATEGORY:
                id = network_listbox.add_plugin_item (plugin_item);
                break;

            default:
                break;
        }

        return id;
    }

    public bool update_plugin_item (Files.SidebarPluginItem item, uint32 item_id) {
        if (item_id == 0) {
            return false;
        }

        SidebarItemInterface? row = SidebarItemInterface.get_item (item_id);
        if (row == null) {
            return false;
        }

        row.update_plugin_data (item);

        return true;
    }

    private string? clicked_uri = null;

    private static bool same_location (string uri_a, string uri_b) {
        return GLib.File.new_for_uri (uri_a).equal (GLib.File.new_for_uri (uri_b));
    }

    uint sync_timeout_id = 0;
    public void sync_uri (string location) {
        if (sync_timeout_id > 0) {
            Source.remove (sync_timeout_id);
        }

        if (clicked_uri == null || !same_location (clicked_uri, location)) {
            clicked_uri = null; // Navigated elsewhere: coming back through folders does not re-highlight
            selected_uri = "";
            sync_timeout_id = Timeout.add (100, () => {
                if (loading) {
                    return Source.CONTINUE;
                }

                sync_timeout_id = 0;
                bookmark_listbox.unselect_all_items ();
                device_listbox.unselect_all_items ();
                network_listbox.unselect_all_items ();
                return Source.REMOVE;
            });

            return;
        }

        selected_uri = location;
        sync_timeout_id = Timeout.add (100, () => {
            if (loading) { // Wait until bookmarks are constructed
                return Source.CONTINUE;
            }

            sync_timeout_id = 0;
            /* select_uri () will unselect other uris in each listbox */
            bookmark_listbox.select_uri (location);
            device_listbox.select_uri (location);
            network_listbox.select_uri (location);

            return Source.REMOVE;
        });
    }

    /* Throttle rate of destroying and re-adding listbox rows */
    uint reload_timeout_id = 0;
    public void reload () {
        if (reload_timeout_id > 0) {
            return;
        }

        reload_timeout_id = Timeout.add (300, () => {
            reload_timeout_id = 0;
            refresh ();

            plugins.update_sidebar (this);
            sync_uri (selected_uri);
            return false;
        });
    }

    public void on_free_space_change () {
        /* We cannot be sure which devices will experience a freespace change so refresh all */
        device_listbox.refresh_info ();
    }

    public void focus () {
        bookmark_listbox.focus ();
    }

    private class SidebarExpander : Gtk.ToggleButton {
        public string expander_label { get; construct; }
        private static Gtk.CssProvider expander_provider;

        public SidebarExpander (string label) {
            Object (expander_label: label);
        }

        static construct {
            expander_provider = new Gtk.CssProvider ();
            expander_provider.load_from_resource ("/io/elementary/files/SidebarExpander.css");
        }

        construct {
            var title = new Gtk.Label (expander_label) {
                hexpand = true,
                xalign = 0
            };

            var arrow = new Gtk.Spinner ();

            unowned Gtk.StyleContext arrow_style_context = arrow.get_style_context ();
            arrow_style_context.add_class (Gtk.STYLE_CLASS_ARROW);
            arrow_style_context.add_provider (expander_provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);

            var box = new Gtk.Box (HORIZONTAL, 0);
            box.add (title);
            box.add (arrow);

            child = box;

            unowned Gtk.StyleContext style_context = get_style_context ();
            style_context.add_class (Granite.STYLE_CLASS_H4_LABEL);
            style_context.add_class (Gtk.STYLE_CLASS_EXPANDER);
            style_context.add_provider (expander_provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
        }
    }
}

/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 elementary, Inc. (https://elementary.io)
 *                         2010 mathijshenquet
 */

/* Nautilus-style view switcher: one button showing the current view's icon with a
 * drop-down arrow; the popover lists Grid, List and Columns with their shortcuts. */
public class Files.View.Chrome.ViewSwitcher : Gtk.Box {
    public GLib.SimpleAction action { get; construct; }

    private Gtk.Image mode_image;
    private Gtk.MenuButton menu_button;
    private Gtk.ModelButton[] mode_buttons = {};

    public ViewSwitcher (GLib.SimpleAction view_mode_action) {
        Object (action: view_mode_action);
    }

    construct {
        var menu_box = new Gtk.Box (VERTICAL, 0) {
            margin_top = 6,
            margin_bottom = 6
        };

        add_mode_button (menu_box, ViewMode.ICON, _("View as Grid"));
        add_mode_button (menu_box, ViewMode.LIST, _("View as List"));
        add_mode_button (menu_box, ViewMode.MILLER_COLUMNS, _("View in Columns"));
        menu_box.show_all ();

        var popover = new Gtk.Popover (null) {
            child = menu_box
        };

        mode_image = new Gtk.Image.from_icon_name (get_icon_name (ViewMode.ICON), Gtk.IconSize.BUTTON);

        var button_box = new Gtk.Box (HORIZONTAL, 4);
        button_box.add (mode_image);
        button_box.add (new Gtk.Image.from_icon_name ("pan-down-symbolic", Gtk.IconSize.BUTTON));

        menu_button = new Gtk.MenuButton () {
            child = button_box,
            popover = popover,
            tooltip_text = _("View"),
            valign = Gtk.Align.CENTER
        };
        menu_button.get_style_context ().add_class (Gtk.STYLE_CLASS_FLAT);

        valign = Gtk.Align.CENTER;
        add (menu_button);
    }

    private void add_mode_button (Gtk.Box box, uint32 id, string label) {
        var image = new Gtk.Image.from_icon_name (get_icon_name (id), Gtk.IconSize.MENU);
        var accel_label = new Granite.AccelLabel (label, get_accel_for_id (id));

        var content = new Gtk.Box (HORIZONTAL, 12);
        content.add (image);
        content.add (accel_label);

        var button = new Gtk.ModelButton () {
            role = Gtk.ButtonRole.RADIO
        };
        // Replace the ModelButton's default label with icon + label + shortcut
        var default_child = button.get_child ();
        if (default_child != null) {
            button.remove (default_child);
        }
        button.add (content);
        button.set_data<uint32> ("id", id);
        button.clicked.connect (() => {
            action.activate (new Variant.uint32 (id));
        });

        mode_buttons += button;
        box.add (button);
    }

    private static string get_icon_name (uint32 id) {
        switch (id) {
            case ViewMode.LIST:
                return "view-list-symbolic";
            case ViewMode.MILLER_COLUMNS:
                return "view-column-symbolic";
            default:
                return "view-grid-symbolic";
        }
    }

    private string? get_accel_for_id (uint32 id) {
        var app = (Gtk.Application)Application.get_default ();
        var detailed_name = Action.print_detailed_name ("win." + action.name, new Variant.uint32 (id));
        var accels = app.get_accels_for_action (detailed_name);
        return accels.length > 0 ? accels[0] : null;
    }

    public void set_mode (uint32 mode) {
        mode_image.icon_name = get_icon_name (mode);
        foreach (var button in mode_buttons) {
            button.active = button.get_data<uint32> ("id") == mode;
        }

        action.activate (new Variant.uint32 (mode));
    }
}

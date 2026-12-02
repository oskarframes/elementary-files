/*
 * SPDX-License-Identifier: GPL-2.0-or-later
 * SPDX-FileCopyrightText: 2020-2025 elementary, Inc. (https://elementary.io)
 *
 * Authors : Andres Mendez <shiruken@gmail.com>
 */

public class Files.View.DetailsColumn : Gtk.Bin {
    public int width {
        get {
            return PREVIEW_SIZE + 2 * PREVIEW_H_MARGIN;
        }
    }

    public Files.File file { get; construct; }
    public Files.AbstractDirectoryView view { get; construct; }

    private const int PREVIEW_SIZE = 512;
    private const int ICON_PREVIEW_SIZE = 128; // Largest size for (non-thumbnail) file type icons
    private const int MAX_IMAGE_LOAD_SIZE = 2048; // Images are loaded scaled down to at most this
    private const double PDF_RENDER_SIZE = 1200; // Longer side of the rendered first PDF page
    private const int PREVIEW_H_MARGIN = 24;
    private const int MAX_PREVIEW_FILE_SIZE = 2 * 8 * 1024 * 1024; // 2MB
    /* True once the preview content is complete (images load asynchronously). Miller keeps
     * showing the previous preview until then, so switching files does not flicker */
    public bool is_ready { get; private set; default = false; }
    private GLib.Cancellable? cancellable;
    private Gtk.Label resolution_value;
    private bool previewing_text = false;

    public DetailsColumn (Files.File file, Files.AbstractDirectoryView view) {
        Object (
            file: file,
            view: view
        );
    }

    construct {
        cancellable = new GLib.Cancellable ();
        var file_real_size = PropertiesWindow.file_real_size (file);

        var info_grid = new Gtk.Grid () {
            column_spacing = 6,
            row_spacing = 6
        };

        /* Scales to fit whatever space is left to the right of the columns */
        var file_image = new PreviewImage ();

        var file_text = new Gtk.TextView () {
            cursor_visible = false,
            editable = false,
            top_margin = 12,
            bottom_margin = 12,
            left_margin = 12,
            right_margin = 12,
        };

        Gdk.Pixbuf? ico_pix = file.get_icon_pixbuf (
            PREVIEW_SIZE, get_scale_factor (), Files.File.IconFlags.NONE
        );

        if (ico_pix != null) {
            file_image.max_size = ICON_PREVIEW_SIZE;
            file_image.pixbuf = ico_pix;
        }

        // overwriting, yes, but easier on the boolean
        if (file.is_readable () && file_real_size <= MAX_PREVIEW_FILE_SIZE) {
            /* Files in Recent (recent://) or Trash have no local path themselves: preview the file
             * they stand for. Without a path the PDF preview would crash (NULL to Poppler) */
            var preview_location = file.location;
            if (preview_location.get_path () == null) {
                var target_uri = file.get_display_target_uri ();
                if (target_uri != null && target_uri != "") {
                    preview_location = GLib.File.new_for_uri (target_uri);
                }
            }

            var filename = preview_location.get_path ();

            if (file.is_image ()) {
                load_image.begin (preview_location, file_image, (obj, res) => {
                    load_image.end (res);
                    is_ready = true;
                });

            // thanks to https://wiki.gnome.org/Projects/Vala/PopplerSample
            } else if (file.is_pdf () && filename != null) {
                try {
                    var doc = new Poppler.Document.from_file (
                        Filename.to_uri (filename), null
                    );

                    var page = doc.get_page (0); //TODO: multi-page?

                    /* Render the first page at its own aspect ratio, about PDF_RENDER_SIZE px on
                     * its longer side; the preview widget then scales it to fit */
                    double page_width, page_height;
                    page.get_size (out page_width, out page_height);
                    var render_scale = PDF_RENDER_SIZE / double.max (page_width, page_height);
                    var surface_width = int.max (1, (int) (page_width * render_scale));
                    var surface_height = int.max (1, (int) (page_height * render_scale));

                    var surface = new Cairo.ImageSurface (
                        Cairo.Format.ARGB32, surface_width, surface_height
                    );

                    var ctx = new Cairo.Context (surface);
                    ctx.set_source_rgb (1, 1, 1);
                    ctx.paint ();
                    ctx.scale (render_scale, render_scale);
                    page.render (ctx);

                    var pdf_pix = Gdk.pixbuf_get_from_surface (
                        surface, 0, 0, surface_width, surface_height
                    );

                    file_image.max_size = int.MAX;
                    file_image.pixbuf = pdf_pix;
                } catch (Error e) {
                    warning ("Error: %s\n", e.message);
                }
            } else if (file.is_text ()) {
                try {
                    previewing_text = true;
                    uint8[] contents;
                    string etag_out;
                    preview_location.load_contents (null, out contents, out etag_out);

                    var buffer = file_text.get_buffer ();
                    buffer.set_text ((string) contents);
                } catch (Error e) {
                    warning ("Error: %s\n", e.message);
                }
            }
        }

        var name_key_label = make_key_label (_("Name:"));
        var name_value = make_detail_value_label (file.get_display_name ());

        /** begin adapted copy-pasta from PropertiesWindow.construct_info_panel **/
        var size_key_label = make_key_label (_("Size:"));
        var spinner = new Gtk.Spinner () {
            halign = START
        };

        var size_value = make_detail_value_label ("");
        size_value.label = GLib.format_size (file_real_size);

        info_grid.attach (name_key_label, 0, 1);
        info_grid.attach_next_to (name_value, name_key_label, RIGHT);
        info_grid.attach (size_key_label, 0, 2, 1);
        info_grid.attach_next_to (spinner, size_key_label, RIGHT);
        info_grid.attach_next_to (size_value, size_key_label, RIGHT);

        var time_created = FileUtils.get_formatted_time_attribute_from_info (
            file.info,
            FileAttribute.TIME_CREATED,
            Files.Preferences.get_default ().date_format,
            false
        );

        int n = 5;
        if (time_created != "") {
            var key_label = make_key_label (_("Created:"));
            var value_label = make_detail_value_label (time_created);
            info_grid.attach (key_label, 0, n, 1, 1);
            info_grid.attach_next_to (value_label, key_label, RIGHT, 3, 1);
            n++;
        }

        var time_modified = FileUtils.get_formatted_time_attribute_from_info (
            file.info,
            FileAttribute.TIME_MODIFIED,
            Files.Preferences.get_default ().date_format,
            false
        );

        if (time_modified != "") {
            var key_label = make_key_label (_("Modified:"));
            var value_label = make_detail_value_label (time_modified);
            info_grid.attach (key_label, 0, n, 1, 1);
            info_grid.attach_next_to (value_label, key_label, RIGHT, 3, 1);
            n++;
        }

        if (file.is_trashed ()) {
            var deletion_date = FileUtils.get_formatted_time_attribute_from_info (
                file.info,
                FileAttribute.TRASH_DELETION_DATE,
                Files.Preferences.get_default ().date_format,
                false
            );

            if (deletion_date != "") {
                var key_label = make_key_label (_("Deleted:"));
                var value_label = make_detail_value_label (deletion_date);
                info_grid.attach (key_label, 0, n, 1, 1);
                info_grid.attach_next_to (value_label, key_label, RIGHT, 3, 1);
                n++;
            }
        }

        var ftype = filetype (file);
        var mimetype_key = make_key_label (_("Media type:"));
        var mimetype_value = make_detail_value_label (ftype);
        info_grid.attach (mimetype_key, 0, n, 1, 1);
        info_grid.attach_next_to (mimetype_value, mimetype_key, RIGHT, 3, 1);
        n++;

        if (file.is_image ()) {
            var resolution_key = make_key_label (_("Resolution:"));
            resolution_value = make_detail_value_label (resolution (file));
            info_grid.attach (resolution_key, 0, n, 1, 1);
            info_grid.attach_next_to (resolution_value, resolution_key, RIGHT, 3, 1);
            n++;
        }

        if (file.info.get_attribute_boolean (GLib.FileAttribute.STANDARD_IS_SYMLINK)) {
            var key_label = make_key_label (_("Target:"));
            var value_label = make_detail_value_label (
                file.info.get_attribute_byte_string (GLib.FileAttribute.STANDARD_SYMLINK_TARGET)
            );
            info_grid.attach (key_label, 0, n, 1, 1);
            info_grid.attach_next_to (value_label, key_label, RIGHT, 3, 1);
            n++;
        }

        if (file.is_trashed ()) {
            var key_label = make_key_label (_("Original Location:"));
            var value_label = make_detail_value_label (original_location (file));
            info_grid.attach (key_label, 0, n, 1, 1);
            info_grid.attach_next_to (value_label, key_label, RIGHT, 3, 1);
            n++;
        }

        var more_info_button = new Gtk.Button.with_label (_("Properties…")) {
            halign = END
        };

        info_grid.halign = CENTER;

        var box = new Gtk.Box (VERTICAL, 12) {
            margin_top = 12,
            margin_bottom = 12,
            margin_start = 12,
            margin_end = 12,
        };

        if (previewing_text) {
            var text_window = new Gtk.ScrolledWindow (null, null) {
                child = file_text,
                hexpand = true,
                vexpand = true
            };
            text_window.get_style_context ().add_class ("files-preview-text");

            box.add (text_window);
        } else {
            box.add (file_image);
        }

        box.add (info_grid);
        box.add (more_info_button);

        /* No scrolled window: the preview takes exactly the space it is given and the image
         * shrinks to fit, so there is no vertical scrolling */
        child = box;
        show_all ();

        if (!file.is_image () || !file.is_readable () || file_real_size > MAX_PREVIEW_FILE_SIZE) {
            is_ready = true;
        }

        destroy.connect (() => {
            cancellable.cancel ();
        });

        more_info_button.clicked.connect (() => {
            var the_file_in_a_list = new GLib.List<Files.File> ();
            the_file_in_a_list.append (file);
            new View.PropertiesWindow (the_file_in_a_list, view, Files.get_active_window ());
        });
    }

    /* One line, shortened in the middle if needed: the info must not widen the preview
     * pane or change its height from file to file */
    private static Gtk.Label make_detail_value_label (string text) {
        var label = make_value_label (text);
        label.wrap = false;
        label.lines = -1;
        label.ellipsize = Pango.EllipsizeMode.MIDDLE;
        if (text != "") {
            label.tooltip_text = text;
        }
        return label;
    }

    private async void load_image (GLib.File location, PreviewImage image) {
        try {
            var stream = yield location.read_async (GLib.Priority.DEFAULT, cancellable);
            var pixbuf = yield new Gdk.Pixbuf.from_stream_at_scale_async (
                stream, MAX_IMAGE_LOAD_SIZE, MAX_IMAGE_LOAD_SIZE, true, cancellable
            );
            stream.close ();

            var oriented = pixbuf.apply_embedded_orientation (); // Respect camera rotation
            image.max_size = int.MAX;
            image.pixbuf = oriented != null ? oriented : pixbuf;
        } catch (Error e) {
            if (!(e is IOError.CANCELLED)) {
                warning ("Could not load image preview: %s", e.message);
            }
        }
    }

    /* Draws a pixbuf scaled down (never up) to fit its allocation, keeping the aspect ratio */
    private class PreviewImage : Gtk.DrawingArea {
        public Gdk.Pixbuf? pixbuf { get; set; default = null; }
        public int max_size { get; set; default = int.MAX; } // In logical pixels

        private Gdk.Pixbuf? scaled = null;

        construct {
            hexpand = true;
            vexpand = true;
            set_size_request (64, 64);
            notify["pixbuf"].connect (() => {
                scaled = null;
                queue_draw ();
            });
        }

        private const double CORNER_RADIUS = 10;

        private static void rounded_rectangle (Cairo.Context cr, double x, double y, double w, double h, double r) {
            r = double.min (r, double.min (w, h) / 2);
            cr.new_sub_path ();
            cr.arc (x + w - r, y + r, r, -Math.PI / 2, 0);
            cr.arc (x + w - r, y + h - r, r, 0, Math.PI / 2);
            cr.arc (x + r, y + h - r, r, Math.PI / 2, Math.PI);
            cr.arc (x + r, y + r, r, Math.PI, 3 * Math.PI / 2);
            cr.close_path ();
        }

        public override bool draw (Cairo.Context cr) {
            if (pixbuf == null) {
                return false;
            }

            var scale = get_scale_factor ();
            var width = get_allocated_width () * scale;
            var height = get_allocated_height () * scale;
            var max = max_size < int.MAX / scale ? max_size * scale : int.MAX;

            double factor = double.min (
                double.min ((double) width / pixbuf.width, (double) height / pixbuf.height),
                double.min (1.0, (double) max / int.max (pixbuf.width, pixbuf.height))
            );

            var target_width = int.max (1, (int) (pixbuf.width * factor));
            var target_height = int.max (1, (int) (pixbuf.height * factor));

            if (scaled == null || scaled.width != target_width || scaled.height != target_height) {
                scaled = pixbuf.scale_simple (target_width, target_height, Gdk.InterpType.BILINEAR);
            }

            var x = (width - target_width) / 2;
            var y = (height - target_height) / 2;
            cr.save ();
            cr.scale (1.0 / scale, 1.0 / scale);
            if (max_size == int.MAX) {
                // Pictures and pages get rounded corners (not the file type icons)
                rounded_rectangle (cr, x, y, target_width, target_height, CORNER_RADIUS * scale);
                cr.clip ();
            }

            Gdk.cairo_set_source_pixbuf (cr, scaled, x, y);
            cr.paint ();
            cr.restore ();
            return true;
        }
    }

    /** Also an adjusted copy from PropertiesWindow **/
    public static string original_location (Files.File file) {
        /* print orig location of trashed files */
        if (file.info.get_attribute_byte_string (FileAttribute.TRASH_ORIG_PATH) != null) {
            var trash_orig_loc = get_common_trash_orig (file);
            if (trash_orig_loc != null) {
                var orig_pth = file.info.get_attribute_byte_string (FileAttribute.TRASH_ORIG_PATH);
                return "<a href=\"" + get_parent_loc (orig_pth).get_uri () + "\">" + trash_orig_loc + "</a>";
            }
        }

        return _("Unknown");
    }

    public static string filetype (Files.File file) {
        return file.content_type;
    }

    private async void get_resolution (Files.File goffile) {
        GLib.FileInputStream? stream = null;
        var file = goffile.location;
        var resolution = _("Could not be determined");

        try {
            stream = yield file.read_async (0, cancellable);
            if (stream == null) {
                error ("Could not read image file's size data");
            } else {
                var pixbuf = yield new Gdk.Pixbuf.from_stream_async (stream, cancellable);
                goffile.width = pixbuf.get_width ();
                goffile.height = pixbuf.get_height ();
                resolution = goffile.width.to_string () + " × " + goffile.height.to_string () + " px";
            }
        } catch (Error e) {
            warning ("Error loading image resolution in PropertiesWindow: %s", e.message);
        }

        try {
            stream.close ();
        } catch (GLib.Error e) {
            debug ("Error closing stream in get_resolution: %s", e.message);
        }

        resolution_value.label = resolution;
    }

    private string resolution (Files.File file) {
        if (file.width > 0) { /* resolution has already been determined */
            return file.width.to_string () + " × " + file.height.to_string () + " px";
        } else {
            /* Async function will update info when resolution determined */
            get_resolution.begin (file);
            return _("Loading…");
        }
    }

    public static string get_common_trash_orig (Files.File file) {
        GLib.File loc = get_parent_loc (file.info.get_attribute_byte_string (FileAttribute.TRASH_ORIG_PATH));
        string path = null;

        if (loc == null) {
            path = "/";
        } else {
            path = loc.get_parse_name ();
        }

        return path;
    }

    public static GLib.File? get_parent_loc (string path) {
        var loc = GLib.File.new_for_path (path);
        return loc.get_parent ();
    }
}

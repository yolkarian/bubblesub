/* Renders one SVG to a PNG at a requested pixel size.
 *
 * The portable packager uses it to pre-render the Adwaita symbolic icons:
 * GTK loads those through GdkPixbuf's SVG loader module, and that module only
 * works when its librsvg is the version it was compiled against. Pre-rendering
 * turns them into PNG, which gdk-pixbuf decodes natively, so the bundle
 * carries no SVG-loader dependency at all.
 *
 *   svg2png <in.svg> <out.png> <size>
 */
#include <librsvg/rsvg.h>
#include <cairo.h>
#include <glib.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc < 4) {
        g_printerr("usage: svg2png <in.svg> <out.png> <size>\n");
        return 2;
    }
    GError *err = NULL;
    RsvgHandle *handle = rsvg_handle_new_from_file(argv[1], &err);
    if (!handle) {
        g_printerr("%s: %s\n", argv[1], err->message);
        return 1;
    }
    const int size = atoi(argv[3]);
    cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, size, size);
    cairo_t *cr = cairo_create(surface);
    RsvgRectangle viewport = { 0, 0, size, size };
    const gboolean ok = rsvg_handle_render_document(handle, cr, &viewport, &err);
    cairo_destroy(cr);
    if (!ok) {
        g_printerr("%s: %s\n", argv[1], err->message);
        cairo_surface_destroy(surface);
        return 1;
    }
    const cairo_status_t status = cairo_surface_write_to_png(surface, argv[2]);
    cairo_surface_destroy(surface);
    if (status != CAIRO_STATUS_SUCCESS) {
        g_printerr("%s: cairo %d\n", argv[2], status);
        return 1;
    }
    return 0;
}

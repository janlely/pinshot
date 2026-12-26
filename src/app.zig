const std = @import("std");
const types = @import("types.zig");
const png = @import("png.zig");
const util = @import("util.zig");

const c = @import("c");

/// Copy a captured image to the system clipboard as `image/png`.
///
/// Wayland drops a clipboard selection when its owning client disconnects, so
/// the main screenshot process forks: the child initializes GTK, advertises the
/// PNG on the clipboard and keeps serving it in a main loop. The parent returns
/// immediately and exits as normal.
pub fn copyToClipboard(allocator: std.mem.Allocator, img: types.ImageBuffer) !void {
    const pid = c.fork();
    if (pid < 0) return error.ClipboardFailed;
    if (pid > 0) return; // parent: done

    // ---- child: own + serve the clipboard ----
    // Close every fd inherited from the parent (notably its Wayland display
    // socket) so the compositor sees the screenshot connection drop and
    // removes the overlay once the parent exits.
    c.closefrom(3);

    _ = c.gtk_init();

    var png_buf = util.PngBufferWriter.init(allocator, 1024 * 1024) catch std.process.exit(1);
    png.writePng(allocator, png_buf.writer(), img) catch std.process.exit(1);

    const bytes = c.g_bytes_new(png_buf.items().ptr, png_buf.items().len);
    png_buf.deinit();
    if (bytes == null) std.process.exit(1);

    const display = c.gdk_display_get_default();
    if (display == null) std.process.exit(1);
    const clipboard = c.gdk_display_get_clipboard(display);
    if (clipboard == null) std.process.exit(1);

    const provider = c.gdk_content_provider_new_for_bytes("image/png", bytes);
    if (provider == null) {
        _ = c.g_bytes_unref(bytes);
        std.process.exit(1);
    }
    _ = c.gdk_clipboard_set_content(clipboard, provider);
    _ = c.g_object_unref(@ptrCast(provider));
    _ = c.g_bytes_unref(bytes);

    // Serve the clipboard until this process is replaced (another copy) or
    // killed; a clipboard manager, when present, can take it over.
    const loop = c.g_main_loop_new(null, 0);
    if (loop != null) c.g_main_loop_run(loop);

    std.process.exit(0);
}
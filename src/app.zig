const std = @import("std");
const types = @import("types.zig");
const png = @import("png.zig");
const util = @import("util.zig");

const c = @import("c");

/// Copy a captured image to the clipboard using GTK4's GdkClipboard.
/// Initializes GTK4 briefly, performs the clipboard operation, and exits.
pub fn copyToClipboard(allocator: std.mem.Allocator, img: types.ImageBuffer) !void {
    _ = c.gtk_init();

    // Encode image as PNG in memory
    var png_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
    defer png_buf.deinit();
    try png.writePng(allocator, png_buf.writer(), img);

    const bytes = c.g_bytes_new(png_buf.items().ptr, png_buf.items().len);
    if (bytes == null) return error.ClipboardFailed;
    defer _ = c.g_bytes_unref(bytes);

    const display = c.gdk_display_get_default();
    const clipboard = c.gdk_display_get_clipboard(display);

    const texture = c.gdk_memory_texture_new(
        @intCast(img.width),
        @intCast(img.height),
        c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED,
        bytes,
        @intCast(img.stride),
    );

    if (texture != null) {
        c.gdk_clipboard_set_texture(clipboard, texture);
        _ = c.g_object_unref(texture);
    }
}
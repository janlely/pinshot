//! Backend-agnostic region capture helpers.
//!
//! A desktop backend supplies a `captureOutput`-shaped full-screen capture
//! primitive (screencopy on wlroots, the XDG screenshot portal on GNOME); this
//! module crops it down to a selection rectangle and knows nothing about how
//! the full image was obtained.

const std = @import("std");
const types = @import("types.zig");
const wayland_mod = @import("wayland.zig");
const png = @import("png.zig");
const util = @import("util.zig");

const ImageBuffer = types.ImageBuffer;
const WaylandConnection = wayland_mod.WaylandConnection;

/// A backend's full-screen capture primitive: fill an ImageBuffer with the
/// whole output. Coordinates are pixels, origin at the output's top-left.
pub const CaptureOutputFn = *const fn (allocator: std.mem.Allocator, conn: *WaylandConnection) anyerror!ImageBuffer;

/// Safety margin (per side) excluded from scroll-capture frames: the
/// overlay's solid 2px border around the selection plus a small halo that
/// absorbs antialiasing and any subpixel drift, so no border pixel ever
/// leaks into a stitched frame.
pub const BorderRing: i32 = 4;

/// The content rectangle: selection with the overlay border ring excluded.
pub fn contentRect(rect: types.Rect) types.Rect {
    const r = rect.normalized();
    const b: i32 = BorderRing;
    if (r.w <= 2 * b + 1 or r.h <= 2 * b + 1) return r;
    return types.Rect.init(r.x + b, r.y + b, r.w - 2 * b, r.h - 2 * b);
}

/// Crop a region from a full-output capture.
pub fn captureRegion(
    allocator: std.mem.Allocator,
    capture_output: CaptureOutputFn,
    conn: *WaylandConnection,
    rect: types.Rect,
) !ImageBuffer {
    var full = try capture_output(allocator, conn);
    defer full.deinit(allocator);
    const r = rect.normalized();
    return full.crop(allocator, @intCast(r.x), @intCast(r.y), @intCast(r.w), @intCast(r.h));
}

/// Capture the output and crop the border-free content of a selection region.
pub fn captureRegionContent(
    allocator: std.mem.Allocator,
    capture_output: CaptureOutputFn,
    conn: *WaylandConnection,
    rect: types.Rect,
) !ImageBuffer {
    var full = try capture_output(allocator, conn);
    defer full.deinit(allocator);
    const r = contentRect(rect);
    return full.crop(allocator, @intCast(r.x), @intCast(r.y), @intCast(r.w), @intCast(r.h));
}

/// Capture a region and write it to a PNG file.
pub fn captureToPng(
    allocator: std.mem.Allocator,
    capture_output: CaptureOutputFn,
    conn: *WaylandConnection,
    rect: types.Rect,
    filepath: []const u8,
) !void {
    var img = try captureRegion(allocator, capture_output, conn, rect);
    defer img.deinit(allocator);
    var png_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
    defer png_buf.deinit();
    try png.writePng(allocator, png_buf.writer(), img);
    try util.writeFile(filepath, png_buf.items());
    std.debug.print("Captured {}x{}+{}+{} -> {s}\n", .{ img.width, img.height, rect.x, rect.y, filepath });
}

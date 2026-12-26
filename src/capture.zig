const std = @import("std");
const types = @import("types.zig");
const wayland_mod = @import("wayland.zig");
const png = @import("png.zig");
const util = @import("util.zig");

const c = @import("c");

// Translate-c produces struct_ prefixed names for C structs without typedefs.
// Core Wayland (wl_*) types have typedefs; extension protocols don't.
const zwlr_screencopy_manager_v1 = c.struct_zwlr_screencopy_manager_v1;
const zwlr_screencopy_frame_v1 = c.struct_zwlr_screencopy_frame_v1;

const ImageBuffer = types.ImageBuffer;
const WaylandConnection = wayland_mod.WaylandConnection;
const ShmBuffer = wayland_mod.ShmBuffer;

const CaptureState = struct {
    done: bool,
    failed: bool,
    has_metadata: bool,
    format: u32,
    width: u32,
    height: u32,
    stride: u32,
    y_invert: bool,
    shm_data: ?[]u8,
    shm_size: usize,
};

/// Capture an output using zwlr_screencopy v2+.
pub fn captureOutput(
    allocator: std.mem.Allocator,
    conn: *WaylandConnection,
) !ImageBuffer {
    if (conn.screencopy_manager == null) return error.CaptureFailed;

    const frame = c.zwlr_screencopy_manager_v1_capture_output(
        conn.screencopy_manager,
        0,
        conn.output,
    ) orelse return error.CaptureFailed;
    defer c.zwlr_screencopy_frame_v1_destroy(frame);

    var state = CaptureState{
        .done = false,
        .failed = false,
        .has_metadata = false,
        .format = 0,
        .width = 0,
        .height = 0,
        .stride = 0,
        .y_invert = false,
        .shm_data = null,
        .shm_size = 0,
    };

    _ = c.zwlr_screencopy_frame_v1_add_listener(frame, &frameListener, &state);

    while (!state.has_metadata and !state.failed) {
        if (c.wl_display_dispatch(conn.display) < 0) return error.CaptureFailed;
    }
    if (state.failed) return error.CaptureFailed;

    var shm_buf = try wayland_mod.createShmBuffer(conn, @intCast(state.width), @intCast(state.height));
    defer shm_buf.deinit(); // destroy wl_buffer + wl_shm_pool, unmap, close fd
    state.shm_data = shm_buf.data;
    state.shm_size = shm_buf.size;

    _ = c.zwlr_screencopy_frame_v1_copy(frame, shm_buf.buffer);

    state.has_metadata = false;
    state.done = false;
    while (!state.done and !state.failed) {
        if (c.wl_display_dispatch(conn.display) < 0) return error.CaptureFailed;
    }
    if (state.failed) return error.CaptureFailed;

    const stride = state.stride;
    const width = state.width;
    const height = state.height;
    const dst_size = stride * height;
    const dst_data = try allocator.alloc(u8, dst_size);

    if (state.shm_data) |src| {
        if (state.y_invert) {
            var y: u32 = 0;
            while (y < height) : (y += 1) {
                const src_y = height - 1 - y;
                const src_start = src_y * stride;
                const dst_start = y * stride;
                @memcpy(dst_data[dst_start..][0..stride], src[src_start..][0..stride]);
            }
        } else {
            @memcpy(dst_data[0..dst_size], src[0..dst_size]);
        }
    }

    return ImageBuffer{
        .data = dst_data,
        .width = width,
        .height = height,
        .stride = stride,
        .format = .XRGB8888,
        .owned = true,
    };
}

/// Crop a region from a full-output capture.
pub fn captureRegion(
    allocator: std.mem.Allocator,
    conn: *WaylandConnection,
    rect: types.Rect,
) !ImageBuffer {
    var full = try captureOutput(allocator, conn);
    defer full.deinit(allocator);
    const r = rect.normalized();
    return full.crop(allocator, @intCast(r.x), @intCast(r.y), @intCast(r.w), @intCast(r.h));
}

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

/// Capture the output and crop the border-free content of a selection region.
pub fn captureRegionContent(
    allocator: std.mem.Allocator,
    conn: *WaylandConnection,
    rect: types.Rect,
) !ImageBuffer {
    var full = try captureOutput(allocator, conn);
    defer full.deinit(allocator);
    const r = contentRect(rect);
    return full.crop(allocator, @intCast(r.x), @intCast(r.y), @intCast(r.w), @intCast(r.h));
}

/// Capture a region and write to PNG file.
pub fn captureToPng(
    allocator: std.mem.Allocator,
    conn: *WaylandConnection,
    rect: types.Rect,
    filepath: []const u8,
) !void {
    var img = try captureRegion(allocator, conn, rect);
    defer img.deinit(allocator);
    var png_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
    defer png_buf.deinit();
    try png.writePng(allocator, png_buf.writer(), img);
    try util.writeFile(filepath, png_buf.items());
    std.debug.print("Captured {}x{}+{}+{} -> {s}\n", .{ img.width, img.height, rect.x, rect.y, filepath });
}

// ---- Screencopy frame listener callbacks ----
fn frameBufferHandler(
    data: ?*anyopaque,
    _: ?*c.zwlr_screencopy_frame_v1,
    format: u32,
    width: u32,
    height: u32,
    stride: u32,
) callconv(.c) void {
    const state: *CaptureState = @ptrCast(@alignCast(data));
    state.format = format;
    state.width = width;
    state.height = height;
    state.stride = stride;
    state.has_metadata = true;
}

fn frameFlagsHandler(
    data: ?*anyopaque,
    _: ?*c.zwlr_screencopy_frame_v1,
    flags: u32,
) callconv(.c) void {
    const state: *CaptureState = @ptrCast(@alignCast(data));
    state.y_invert = (flags & 0x1) != 0;
}

fn frameReadyHandler(
    data: ?*anyopaque,
    _: ?*c.zwlr_screencopy_frame_v1,
    _: u32,
    _: u32,
    _: u32,
) callconv(.c) void {
    const state: *CaptureState = @ptrCast(@alignCast(data));
    state.done = true;
}

fn frameFailedHandler(
    data: ?*anyopaque,
    _: ?*c.zwlr_screencopy_frame_v1,
) callconv(.c) void {
    const state: *CaptureState = @ptrCast(@alignCast(data));
    state.failed = true;
    state.done = true;
}

fn frameDamageHandler(_: ?*anyopaque, _: ?*c.zwlr_screencopy_frame_v1, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
fn frameDmabufHandler(_: ?*anyopaque, _: ?*c.zwlr_screencopy_frame_v1, _: u32, _: u32, _: u32) callconv(.c) void {}
fn frameBufferDoneHandler(_: ?*anyopaque, _: ?*c.zwlr_screencopy_frame_v1) callconv(.c) void {}

const frameListener = c.zwlr_screencopy_frame_v1_listener{
    .buffer = frameBufferHandler,
    .flags = frameFlagsHandler,
    .ready = frameReadyHandler,
    .failed = frameFailedHandler,
    .damage = frameDamageHandler,
    .linux_dmabuf = frameDmabufHandler,
    .buffer_done = frameBufferDoneHandler,
};
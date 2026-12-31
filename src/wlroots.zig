//! wlroots Wayland backend.
//!
//! Implements the two primitives that differ between desktop environments:
//! the overlay surface (`zwlr_layer_shell_v1`) and full-screen capture
//! (`zwlr_screencopy_manager_v1`). Everything else — the Wayland connection,
//! SHM buffers, input, and the overlay's feature logic — is shared.

const std = @import("std");
const c = @import("c");
const types = @import("types.zig");
const wayland_mod = @import("wayland.zig");
const shell_mod = @import("shell.zig");

const ImageBuffer = types.ImageBuffer;
const WaylandConnection = wayland_mod.WaylandConnection;
const Shell = shell_mod.Shell;

// ---- Overlay surface (zwlr_layer_shell_v1) ----

/// Create a full-screen layer-shell overlay on the connection's output and
/// wait for its first configure. Fills `shell.width`/`shell.height`.
pub fn createShell(conn: *WaylandConnection, shell: *Shell) !void {
    if (conn.layer_shell == null) return error.WaylandConnectionFailed;

    shell.wl_surface = c.wl_compositor_create_surface(conn.compositor);
    if (shell.wl_surface == null) return error.WaylandConnectionFailed;

    shell.layer_surface = c.zwlr_layer_shell_v1_get_layer_surface(
        conn.layer_shell,
        shell.wl_surface,
        conn.output,
        c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
        "pinshot-overlay",
    );
    if (shell.layer_surface == null) return error.WaylandConnectionFailed;

    const ls = shell.layer_surface.?;
    c.zwlr_layer_surface_v1_set_anchor(ls, c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    c.zwlr_layer_surface_v1_set_exclusive_zone(ls, -1);
    c.zwlr_layer_surface_v1_set_keyboard_interactivity(ls, 1);
    _ = c.zwlr_layer_surface_v1_add_listener(ls, &layerListener, shell);
    c.wl_surface_commit(shell.wl_surface);

    while (!shell.configured) {
        if (c.wl_display_dispatch(conn.display) < 0) return error.WaylandConnectionFailed;
    }
}

fn layerConfigure(data: ?*anyopaque, ls: ?*c.struct_zwlr_layer_surface_v1, serial: u32, w: u32, h: u32) callconv(.c) void {
    const shell: *Shell = @ptrCast(@alignCast(data));
    shell.width = @intCast(w);
    shell.height = @intCast(h);
    shell.configured = true;
    c.zwlr_layer_surface_v1_ack_configure(ls, serial);
}

fn layerClosed(data: ?*anyopaque, _: ?*c.struct_zwlr_layer_surface_v1) callconv(.c) void {
    const shell: *Shell = @ptrCast(@alignCast(data));
    shell.closed = true;
}

const layerListener = c.zwlr_layer_surface_v1_listener{ .configure = layerConfigure, .closed = layerClosed };

// ---- Full-screen capture (zwlr_screencopy_manager_v1) ----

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

/// Capture the bound output using zwlr_screencopy.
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

fn frameBufferHandler(
    data: ?*anyopaque,
    _: ?*c.struct_zwlr_screencopy_frame_v1,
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
    _: ?*c.struct_zwlr_screencopy_frame_v1,
    flags: u32,
) callconv(.c) void {
    const state: *CaptureState = @ptrCast(@alignCast(data));
    state.y_invert = (flags & 0x1) != 0;
}

fn frameReadyHandler(
    data: ?*anyopaque,
    _: ?*c.struct_zwlr_screencopy_frame_v1,
    _: u32,
    _: u32,
    _: u32,
) callconv(.c) void {
    const state: *CaptureState = @ptrCast(@alignCast(data));
    state.done = true;
}

fn frameFailedHandler(
    data: ?*anyopaque,
    _: ?*c.struct_zwlr_screencopy_frame_v1,
) callconv(.c) void {
    const state: *CaptureState = @ptrCast(@alignCast(data));
    state.failed = true;
    state.done = true;
}

fn frameDamageHandler(_: ?*anyopaque, _: ?*c.struct_zwlr_screencopy_frame_v1, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
fn frameDmabufHandler(_: ?*anyopaque, _: ?*c.struct_zwlr_screencopy_frame_v1, _: u32, _: u32, _: u32) callconv(.c) void {}
fn frameBufferDoneHandler(_: ?*anyopaque, _: ?*c.struct_zwlr_screencopy_frame_v1) callconv(.c) void {}

const frameListener = c.zwlr_screencopy_frame_v1_listener{
    .buffer = frameBufferHandler,
    .flags = frameFlagsHandler,
    .ready = frameReadyHandler,
    .failed = frameFailedHandler,
    .damage = frameDamageHandler,
    .linux_dmabuf = frameDmabufHandler,
    .buffer_done = frameBufferDoneHandler,
};

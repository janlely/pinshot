const std = @import("std");
const types_mod = @import("types.zig");

const c = @import("c");

const PinshotError = types_mod.PinshotError;

// Translate-c generates struct_ prefixed types for C structs without typedefs.
// Core Wayland types have typedefs (e.g., wl_display = struct_wl_display) but
// extension protocols don't, so we create our own aliases.
pub const ext_image_capture_source_manager_v1 = c.struct_ext_output_image_capture_source_manager_v1;
pub const ext_image_capture_source_v1 = c.struct_ext_image_capture_source_v1;
pub const ext_image_copy_capture_manager_v1 = c.struct_ext_image_copy_capture_manager_v1;
pub const ext_image_copy_capture_session_v1 = c.struct_ext_image_copy_capture_session_v1;
pub const zwlr_layer_shell_v1 = c.struct_zwlr_layer_shell_v1;
pub const zwlr_layer_surface_v1 = c.struct_zwlr_layer_surface_v1;
pub const zwlr_screencopy_manager_v1 = c.struct_zwlr_screencopy_manager_v1;
pub const zwlr_screencopy_frame_v1 = c.struct_zwlr_screencopy_frame_v1;
pub const zwp_text_input_manager_v3 = c.struct_zwp_text_input_manager_v3;
pub const zwp_text_input_v3 = c.struct_zwp_text_input_v3;
pub const xdg_wm_base = c.struct_xdg_wm_base;

/// Wayland connection state shared across modules.
pub const WaylandConnection = struct {
    display: ?*c.wl_display,
    registry: ?*c.wl_registry,
    compositor: ?*c.wl_compositor,
    shm: ?*c.wl_shm,
    seat: ?*c.wl_seat,
    output: ?*c.wl_output,
    output_name: [:0]const u8,

    capture_source_manager: ?*ext_image_capture_source_manager_v1,
    copy_capture_manager: ?*ext_image_copy_capture_manager_v1,
    layer_shell: ?*zwlr_layer_shell_v1,
    screencopy_manager: ?*zwlr_screencopy_manager_v1,
    text_input_manager: ?*zwp_text_input_manager_v3,
    xdg_wm_base: ?*xdg_wm_base,

    output_width: i32,
    output_height: i32,
    output_scale: i32,

    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, output_name: [:0]const u8) !WaylandConnection {
        const display = c.wl_display_connect(null) orelse return error.WaylandConnectionFailed;
        return WaylandConnection{
            .display = display,
            .registry = null,
            .compositor = null,
            .shm = null,
            .seat = null,
            .output = null,
            .output_name = output_name,
            .capture_source_manager = null,
            .copy_capture_manager = null,
            .layer_shell = null,
            .screencopy_manager = null,
            .text_input_manager = null,
            .xdg_wm_base = null,
            .output_width = 0,
            .output_height = 0,
            .output_scale = 1,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *WaylandConnection) void {
        if (self.capture_source_manager) |m| c.ext_output_image_capture_source_manager_v1_destroy(m);
        if (self.copy_capture_manager) |m| c.ext_image_copy_capture_manager_v1_destroy(m);
        if (self.layer_shell) |s| c.zwlr_layer_shell_v1_destroy(s);
        if (self.screencopy_manager) |m| c.zwlr_screencopy_manager_v1_destroy(m);
        if (self.text_input_manager) |m| c.zwp_text_input_manager_v3_destroy(m);
        if (self.xdg_wm_base) |w| c.xdg_wm_base_destroy(w);
        if (self.compositor) |co| c.wl_compositor_destroy(co);
        if (self.shm) |s| c.wl_shm_destroy(s);
        if (self.seat) |s| c.wl_seat_destroy(s);
        if (self.output) |o| c.wl_output_destroy(o);
        if (self.registry) |r| c.wl_registry_destroy(r);
        if (self.display) |d| c.wl_display_disconnect(d);
    }

    pub fn roundtrip(self: *WaylandConnection) !void {
        if (c.wl_display_roundtrip(self.display) < 0) return error.WaylandConnectionFailed;
    }

    pub fn dispatch(self: *WaylandConnection) !void {
        if (c.wl_display_dispatch_pending(self.display) < 0) return error.WaylandConnectionFailed;
    }

    pub fn dispatchBlocking(self: *WaylandConnection) !void {
        if (c.wl_display_dispatch(self.display) < 0) return error.WaylandConnectionFailed;
    }

    pub fn getFd(self: *WaylandConnection) i32 {
        return c.wl_display_get_fd(self.display);
    }
};

// ---- Registry handler ----
fn registryHandler(
    data: ?*anyopaque,
    registry: ?*c.wl_registry,
    name: u32,
    interface: [*c]const u8,
    version: u32,
) callconv(.c) void {
    const conn: *WaylandConnection = @ptrCast(@alignCast(data));
    const iface_str = std.mem.span(interface);

    if (std.mem.eql(u8, iface_str, "wl_compositor")) {
        conn.compositor = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_compositor_interface, @min(version, 5)));
    } else if (std.mem.eql(u8, iface_str, "wl_shm")) {
        conn.shm = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_shm_interface, @min(version, 1)));
    } else if (std.mem.eql(u8, iface_str, "wl_seat")) {
        conn.seat = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_seat_interface, @min(version, 5)));
    } else if (std.mem.eql(u8, iface_str, "wl_output")) {
        conn.output = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_output_interface, @min(version, 3)));
    } else if (std.mem.eql(u8, iface_str, "ext_image_capture_source_manager_v1")) {
        conn.capture_source_manager = @ptrCast(c.wl_registry_bind(
            registry,
            name,
            &c.ext_output_image_capture_source_manager_v1_interface,
            @min(version, 1),
        ));
    } else if (std.mem.eql(u8, iface_str, "ext_image_copy_capture_session_manager_v1")) {
        conn.copy_capture_manager = @ptrCast(c.wl_registry_bind(
            registry,
            name,
            &c.ext_image_copy_capture_manager_v1_interface,
            @min(version, 1),
        ));
    } else if (std.mem.eql(u8, iface_str, "zwlr_layer_shell_v1")) {
        conn.layer_shell = @ptrCast(c.wl_registry_bind(
            registry,
            name,
            &c.zwlr_layer_shell_v1_interface,
            @min(version, 4),
        ));
    } else if (std.mem.eql(u8, iface_str, "zwlr_screencopy_manager_v1")) {
        conn.screencopy_manager = @ptrCast(c.wl_registry_bind(
            registry,
            name,
            &c.zwlr_screencopy_manager_v1_interface,
            @min(version, 3),
        ));
    } else if (std.mem.eql(u8, iface_str, "zwp_text_input_manager_v3")) {
        conn.text_input_manager = @ptrCast(c.wl_registry_bind(
            registry,
            name,
            &c.zwp_text_input_manager_v3_interface,
            @min(version, 1),
        ));
    } else if (std.mem.eql(u8, iface_str, "xdg_wm_base")) {
        conn.xdg_wm_base = @ptrCast(c.wl_registry_bind(
            registry,
            name,
            &c.xdg_wm_base_interface,
            @min(version, 4),
        ));
    }
}

fn registryRemover(
    _: ?*anyopaque,
    _: ?*c.wl_registry,
    _: u32,
) callconv(.c) void {}

const registry_listener = c.wl_registry_listener{
    .global = registryHandler,
    .global_remove = registryRemover,
};

pub fn setupRegistry(conn: *WaylandConnection) !void {
    const registry = c.wl_display_get_registry(conn.display);
    if (registry == null) return error.WaylandConnectionFailed;
    conn.registry = registry;
    _ = c.wl_registry_add_listener(registry, &registry_listener, conn);
    try conn.roundtrip();
    if (conn.compositor == null) return error.NoCompositor;
    if (conn.shm == null) return error.NoShm;
}

// ---- Output mode handler ----
fn outputModeHandler(
    data: ?*anyopaque,
    _: ?*c.wl_output,
    flags: u32,
    width: i32,
    height: i32,
    _: i32,
) callconv(.c) void {
    const conn: *WaylandConnection = @ptrCast(@alignCast(data));
    if (flags & c.WL_OUTPUT_MODE_CURRENT != 0) {
        conn.output_width = width;
        conn.output_height = height;
    }
}

fn outputScaleHandler(
    data: ?*anyopaque,
    _: ?*c.wl_output,
    factor: i32,
) callconv(.c) void {
    const conn: *WaylandConnection = @ptrCast(@alignCast(data));
    conn.output_scale = factor;
}

fn outputDoneHandler(_: ?*anyopaque, _: ?*c.wl_output) callconv(.c) void {}
fn outputGeometryHandler(_: ?*anyopaque, _: ?*c.wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
fn outputNameHandler(_: ?*anyopaque, _: ?*c.wl_output, _: [*c]const u8) callconv(.c) void {}

const output_listener = c.wl_output_listener{
    .geometry = outputGeometryHandler,
    .mode = outputModeHandler,
    .done = outputDoneHandler,
    .scale = outputScaleHandler,
    .name = outputNameHandler,
    .description = null,
};

pub fn getOutputInfo(conn: *WaylandConnection) !void {
    if (conn.output == null) return;
    _ = c.wl_output_add_listener(conn.output, &output_listener, conn);
    try conn.roundtrip();
}

// ---- SHM buffer helper ----
pub const ShmBuffer = struct {
    buffer: ?*c.wl_buffer,
    data: []u8,
    size: usize,
    pool: ?*c.wl_shm_pool,
    fd: i32,

    pub fn deinit(self: *ShmBuffer) void {
        if (self.buffer) |b| c.wl_buffer_destroy(b);
        if (self.pool) |p| c.wl_shm_pool_destroy(p);
        if (self.data.len > 0) {
            _ = c.munmap(self.data.ptr, self.size);
        }
        if (self.fd >= 0) {
            _ = c.close(self.fd);
        }
    }
};

pub fn createShmBuffer(conn: *WaylandConnection, width: i32, height: i32) !ShmBuffer {
    const stride = width * 4;
    const size: usize = @intCast(stride * height);

    const name: [*c]const u8 = "pinshot-shm";

    const fd = c.memfd_create(name, c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
    if (fd < 0) return error.BufferCopyFailed;

    if (c.ftruncate(fd, @intCast(size)) < 0) {
        _ = c.close(fd);
        return error.BufferCopyFailed;
    }

    const data_ptr = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
    if (data_ptr == c.MAP_FAILED) {
        _ = c.close(fd);
        return error.BufferCopyFailed;
    }

    const data: []u8 = @as([*]u8, @ptrCast(data_ptr))[0..size];

    const pool = c.wl_shm_create_pool(conn.shm, fd, @intCast(size));
    const buffer = c.wl_shm_pool_create_buffer(pool, 0, width, height, stride, c.WL_SHM_FORMAT_XRGB8888);

    return ShmBuffer{
        .buffer = buffer,
        .data = data,
        .size = size,
        .pool = pool,
        .fd = fd,
    };
}

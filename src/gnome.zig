//! GNOME (Mutter) Wayland backend.
//!
//! GNOME does not implement the wlroots protocols (`zwlr_layer_shell_v1`,
//! `zwlr_screencopy_manager_v1`), so the two desktop-specific primitives are:
//!   - overlay surface: an `xdg_toplevel` mapped fullscreen, and
//!   - full-screen capture: the XDG desktop screenshot portal over D-Bus
//!     (`org.freedesktop.portal.Screenshot`, non-interactive), decoded back
//!     into an ImageBuffer.
//!
//! Input (pointer/keyboard) and SHM/Cairo rendering are standard Wayland core
//! and are shared with the wlroots backend.

const std = @import("std");
const c = @import("c");
const types = @import("types.zig");
const wayland_mod = @import("wayland.zig");
const shell_mod = @import("shell.zig");
const png = @import("png.zig");

const ImageBuffer = types.ImageBuffer;
const WaylandConnection = wayland_mod.WaylandConnection;
const Shell = shell_mod.Shell;

const PORTAL_NAME = "org.freedesktop.portal.Desktop";
const PORTAL_PATH = "/org/freedesktop/portal/desktop";
const SCREENSHOT_IFACE = "org.freedesktop.portal.Screenshot";
const REQUEST_IFACE = "org.freedesktop.portal.Request";
const TIMEOUT_MS: c_uint = 15000;

// ---- Overlay surface (xdg_toplevel fullscreen) ----

/// Create a fullscreen `xdg_toplevel` overlay and wait for its first
/// configure. Fills `shell.width`/`shell.height`.
pub fn createShell(conn: *WaylandConnection, shell: *Shell) !void {
    const wm = conn.xdg_wm_base orelse return error.WaylandConnectionFailed;
    _ = c.xdg_wm_base_add_listener(wm, &xdgWmBaseListener, null);

    shell.wl_surface = c.wl_compositor_create_surface(conn.compositor);
    if (shell.wl_surface == null) return error.WaylandConnectionFailed;

    shell.xdg_surface = c.xdg_wm_base_get_xdg_surface(wm, shell.wl_surface);
    if (shell.xdg_surface == null) return error.WaylandConnectionFailed;
    _ = c.xdg_surface_add_listener(shell.xdg_surface, &xdgSurfaceListener, shell);

    shell.xdg_toplevel = c.xdg_surface_get_toplevel(shell.xdg_surface);
    if (shell.xdg_toplevel == null) return error.WaylandConnectionFailed;
    _ = c.xdg_toplevel_add_listener(shell.xdg_toplevel, &xdgToplevelListener, shell);

    c.xdg_toplevel_set_title(shell.xdg_toplevel, "pinshot");
    c.xdg_toplevel_set_app_id(shell.xdg_toplevel, "pinshot");
    c.xdg_toplevel_set_fullscreen(shell.xdg_toplevel, null);

    c.wl_surface_commit(shell.wl_surface);

    // The first configure sequence ends with xdg_surface.configure, which is
    // where we set `configured`; the toplevel configure just before it has
    // already filled in the fullscreen pixel size.
    while (!shell.configured) {
        if (c.wl_display_dispatch(conn.display) < 0) return error.WaylandConnectionFailed;
    }

    // Defensive: with an (unusual) zero-size configure, fall back to the
    // connection's output dimensions.
    if (shell.width <= 0 or shell.height <= 0) {
        shell.width = conn.output_width;
        shell.height = conn.output_height;
    }
}

/// Create a small, non-fullscreen toplevel (the scroll control bar shown while
/// the full-screen overlay is hidden). It holds keyboard focus so Enter/Esc can
/// finish the capture.
pub fn createControlShell(conn: *WaylandConnection, shell: *Shell, width: i32, height: i32) !void {
    const wm = conn.xdg_wm_base orelse return error.WaylandConnectionFailed;

    shell.wl_surface = c.wl_compositor_create_surface(conn.compositor);
    if (shell.wl_surface == null) return error.WaylandConnectionFailed;

    shell.xdg_surface = c.xdg_wm_base_get_xdg_surface(wm, shell.wl_surface);
    if (shell.xdg_surface == null) return error.WaylandConnectionFailed;
    _ = c.xdg_surface_add_listener(shell.xdg_surface, &xdgSurfaceListener, shell);

    shell.xdg_toplevel = c.xdg_surface_get_toplevel(shell.xdg_surface);
    if (shell.xdg_toplevel == null) return error.WaylandConnectionFailed;
    _ = c.xdg_toplevel_add_listener(shell.xdg_toplevel, &xdgToplevelListener, shell);

    c.xdg_toplevel_set_title(shell.xdg_toplevel, "pinshot");
    c.xdg_toplevel_set_app_id(shell.xdg_toplevel, "pinshot");
    c.wl_surface_commit(shell.wl_surface);

    while (!shell.configured) {
        if (c.wl_display_dispatch(conn.display) < 0) return error.WaylandConnectionFailed;
    }

    // The compositor's suggested size is advisory (often 0 for a fresh window);
    // use the size we asked for.
    shell.width = width;
    shell.height = height;
}

fn xdgWmBasePing(_: ?*anyopaque, wm_base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(wm_base, serial);
}

const xdgWmBaseListener = c.struct_xdg_wm_base_listener{ .ping = xdgWmBasePing };

fn xdgSurfaceConfigure(data: ?*anyopaque, xdg_surface: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
    const shell: *Shell = @ptrCast(@alignCast(data));
    c.xdg_surface_ack_configure(xdg_surface, serial);
    shell.configured = true;
}

const xdgSurfaceListener = c.struct_xdg_surface_listener{ .configure = xdgSurfaceConfigure };

fn xdgToplevelConfigure(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, width: i32, height: i32, _: ?*c.struct_wl_array) callconv(.c) void {
    const shell: *Shell = @ptrCast(@alignCast(data));
    // A configure with zero width/height means "client chooses its own size";
    // keep the last good dimensions so we don't tear down a valid overlay.
    if (width > 0 and height > 0) {
        shell.width = width;
        shell.height = height;
    }
}

fn xdgToplevelClose(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
    const shell: *Shell = @ptrCast(@alignCast(data));
    shell.closed = true;
}

fn xdgToplevelConfigureBounds(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, _: i32, _: i32) callconv(.c) void {}
fn xdgToplevelWmCapabilities(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, _: ?*c.struct_wl_array) callconv(.c) void {}

const xdgToplevelListener = c.struct_xdg_toplevel_listener{
    .configure = xdgToplevelConfigure,
    .close = xdgToplevelClose,
    .configure_bounds = xdgToplevelConfigureBounds,
    .wm_capabilities = xdgToplevelWmCapabilities,
};

// ---- Full-screen capture (XDG screenshot portal) ----

/// Capture the whole desktop via the XDG screenshot portal and return it as an
/// ImageBuffer (BGRA byte order, matching the rest of the codebase).
pub fn captureOutput(allocator: std.mem.Allocator, conn: *WaylandConnection) !ImageBuffer {
    _ = conn;
    const path = try portalScreenshot(allocator);
    defer allocator.free(path);
    defer _ = c.unlink(@ptrCast(path.ptr));

    return png.loadPng(allocator, path);
}

const PortalState = struct {
    allocator: std.mem.Allocator,
    loop: ?*c.GMainLoop,
    uri: ?[]u8,
    response: u32,
    done: bool,
    timed_out: bool,
};

fn portalScreenshot(allocator: std.mem.Allocator) ![:0]u8 {
    var err: ?*c.GError = null;

    const bus = c.g_bus_get_sync(c.G_BUS_TYPE_SESSION, null, @ptrCast(&err));
    if (bus == null) {
        reportGError("g_bus_get_sync", err);
        return error.PortalCaptureFailed;
    }
    defer c.g_object_unref(@ptrCast(bus));

    const proxy = c.g_dbus_proxy_new_sync(
        bus,
        @intCast(c.G_DBUS_PROXY_FLAGS_NONE),
        null,
        PORTAL_NAME,
        PORTAL_PATH,
        SCREENSHOT_IFACE,
        null,
        @ptrCast(&err),
    );
    if (proxy == null) {
        reportGError("g_dbus_proxy_new_sync", err);
        return error.PortalCaptureFailed;
    }
    defer c.g_object_unref(@ptrCast(proxy));

    // options = a{sv}: {"handle_token": <token>, "interactive": false}
    const token = try std.fmt.allocPrint(allocator, "pinshot_{d}_{d}", .{ std.os.linux.getpid(), monotonicMicros() });
    defer allocator.free(token);

    const ty = c.g_variant_type_new("a{sv}");
    if (ty == null) return error.PortalCaptureFailed;
    defer c.g_variant_type_free(ty);

    var b: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&b, ty);
    c.g_variant_builder_add_value(&b, c.g_variant_new_dict_entry(
        c.g_variant_new_string("handle_token"),
        c.g_variant_new_variant(c.g_variant_new_string(@ptrCast(token.ptr))),
    ));
    c.g_variant_builder_add_value(&b, c.g_variant_new_dict_entry(
        c.g_variant_new_string("interactive"),
        c.g_variant_new_variant(c.g_variant_new_boolean(0)),
    ));
    const options = c.g_variant_builder_end(&b);

    var children = [_]?*c.GVariant{
        c.g_variant_new_string(""),
        options,
    };
    const params = c.g_variant_new_tuple(@ptrCast(&children), 2);
    _ = c.g_variant_ref_sink(params);

    const reply = c.g_dbus_proxy_call_sync(
        proxy,
        "Screenshot",
        params,
        @intCast(c.G_DBUS_CALL_FLAGS_NONE),
        -1,
        null,
        @ptrCast(&err),
    );
    c.g_variant_unref(params);
    if (reply == null) {
        reportGError("Screenshot", err);
        return error.PortalCaptureFailed;
    }
    defer c.g_variant_unref(reply);

    // reply type is "(o)": the request object path.
    const handle_v = c.g_variant_get_child_value(reply, 0);
    const req_path = c.g_variant_get_string(handle_v, null);
    const req_path_owned = allocator.dupe(u8, std.mem.span(req_path)) catch {
        c.g_variant_unref(handle_v);
        return error.OutOfMemory;
    };
    defer allocator.free(req_path_owned);
    c.g_variant_unref(handle_v);

    const state = try allocator.create(PortalState);
    defer allocator.destroy(state);
    state.* = .{
        .allocator = allocator,
        .loop = null,
        .uri = null,
        .response = 0,
        .done = false,
        .timed_out = false,
    };

    state.loop = c.g_main_loop_new(null, 0);
    if (state.loop == null) return error.PortalCaptureFailed;
    defer c.g_main_loop_unref(state.loop);

    const sub_id = c.g_dbus_connection_signal_subscribe(
        bus,
        PORTAL_NAME,
        REQUEST_IFACE,
        "Response",
        @as([*c]const u8, @ptrCast(req_path_owned.ptr)),
        null,
        @intCast(c.G_DBUS_SIGNAL_FLAGS_NONE),
        onResponse,
        @ptrCast(state),
        null,
    );
    defer c.g_dbus_connection_signal_unsubscribe(bus, sub_id);

    const timeout_id = c.g_timeout_add(TIMEOUT_MS, onTimeout, @ptrCast(state));

    c.g_main_loop_run(state.loop);

    if (!state.timed_out) _ = c.g_source_remove(timeout_id);

    if (state.timed_out) {
        std.debug.print("pinshot portal: Screenshot timed out\n", .{});
        return error.PortalCaptureFailed;
    }
    if (state.response != 0) {
        std.debug.print("pinshot portal: Screenshot rejected with response {d}\n", .{state.response});
        return error.PortalCaptureFailed;
    }

    const uri = state.uri orelse {
        std.debug.print("pinshot portal: Screenshot returned no uri\n", .{});
        return error.PortalCaptureFailed;
    };

    // Convert the file:// URI to a local path (GLib-allocated).
    const local_ptr = c.g_filename_from_uri(@as([*c]const u8, @ptrCast(uri.ptr)), null, @ptrCast(&err));
    allocator.free(uri);
    if (local_ptr == null) {
        reportGError("g_filename_from_uri", err);
        return error.PortalCaptureFailed;
    }
    defer c.g_free(@ptrCast(local_ptr));

    const span = std.mem.span(@as([*c]const u8, @ptrCast(local_ptr)));
    const path = try allocator.allocSentinel(u8, span.len, 0);
    @memcpy(path[0..span.len], span);
    return path;
}

fn onResponse(
    _: ?*c.GDBusConnection,
    _: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
    parameters: ?*c.GVariant,
    user_data: c.gpointer,
) callconv(.c) void {
    const state: *PortalState = @ptrCast(@alignCast(user_data));

    const child0 = c.g_variant_get_child_value(parameters, 0);
    state.response = c.g_variant_get_uint32(child0);
    c.g_variant_unref(child0);

    // results: a{sv}. Iterate the dict entries explicitly so we handle the
    // `v`-wrapped values unambiguously (no varargs g_variant_lookup).
    const results = c.g_variant_get_child_value(parameters, 1);
    const n: c_ulong = c.g_variant_n_children(results);
    var i: c_ulong = 0;
    while (i < n) : (i += 1) {
        const entry = c.g_variant_get_child_value(results, i); // {sv}
        const key = c.g_variant_get_child_value(entry, 0); // s
        const key_str = c.g_variant_get_string(key, null);
        if (std.mem.eql(u8, std.mem.span(key_str), "uri")) {
            const value = c.g_variant_get_child_value(entry, 1); // v
            const inner = c.g_variant_get_variant(value); // s (unwrap the v)
            const uri_str = c.g_variant_get_string(inner, null);
            state.uri = state.allocator.dupe(u8, std.mem.span(uri_str)) catch null;
            c.g_variant_unref(inner);
            c.g_variant_unref(value);
        }
        c.g_variant_unref(key);
        c.g_variant_unref(entry);
    }
    c.g_variant_unref(results);

    state.done = true;
    c.g_main_loop_quit(state.loop);
}

fn onTimeout(user_data: c.gpointer) callconv(.c) c_int {
    const state: *PortalState = @ptrCast(@alignCast(user_data));
    state.timed_out = true;
    c.g_main_loop_quit(state.loop);
    return 0; // G_SOURCE_REMOVE
}

fn reportGError(where: []const u8, err: ?*c.GError) void {
    if (err) |e| {
        std.debug.print("pinshot portal: {s} failed: {s}\n", .{ where, std.mem.span(@as([*c]const u8, @ptrCast(e.message))) });
        c.g_error_free(e);
    } else {
        std.debug.print("pinshot portal: {s} failed\n", .{where});
    }
}

fn monotonicMicros() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @bitCast(ts.tv_sec)) * 1_000_000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000;
}

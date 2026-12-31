//! GNOME ScreenCast frame source.
//!
//! This grabs whole-monitor frames for the scroll-capture loop via the XDG
//! ScreenCast portal + PipeWire, instead of calling the screenshot portal once
//! per frame (which is slow and plays a shutter sound).
//!
//! Flow:
//!   1. `start` asks the portal for a PipeWire node id and the source size.
//!   2. A background thread runs a PipeWire capture stream hooked to that node
//!      and continuously copies the latest frame into a shared buffer.
//!   3. `grab` returns the most recent frame (cropped/packed to BGRA).

const std = @import("std");
const c = @import("c");
const types = @import("types.zig");

const ImageBuffer = types.ImageBuffer;
const Allocator = std.mem.Allocator;

const PORTAL_NAME = "org.freedesktop.portal.Desktop";
const PORTAL_PATH = "/org/freedesktop/portal/desktop";
const SCREENCAST_IFACE = "org.freedesktop.portal.ScreenCast";
const REQUEST_IFACE = "org.freedesktop.portal.Request";

const SOURCE_TYPE_MONITOR: u32 = 1;
const CURSOR_MODE_HIDDEN: u32 = 1;

const TIMEOUT_MS: c_uint = 15000;
const FIRST_FRAME_TIMEOUT_MS: u32 = 30000;

/// The active grabber (process-global singleton; there is one stream).
var active: ?*Screencast = null;

pub const Screencast = struct {
    allocator: Allocator,
    loop: ?*c.struct_pw_main_loop,
    node_id: u32,
    width: u32,
    height: u32,

    // Owned by the PipeWire thread; only that thread touches it.
    stream: ?*c.struct_pw_stream,

    // Session-bus connection held open for the lifetime of the capture. The
    // portal destroys its screencast node when the client's D-Bus connection
    // drops, so we must keep a reference.
    bus: ?*c.GDBusConnection,

    // Shared between the PipeWire producer and the grabber consumer.
    mt: c.pthread_mutex_t,
    frame: []u8,
    has_frame: bool,
    stop_flag: bool,
    debug_log_count: u32,
    store_logged: bool,

    thread: ?std.Thread,
    thread_spawned: bool,

    pub fn start(allocator: Allocator) !void {
        if (active != null) return;

        const self = try allocator.create(Screencast);
        errdefer allocator.destroy(self);

        const session = try portalSession(allocator);
        const info = session.info;
        const bus_ref = session.bus;
        errdefer c.g_object_unref(@ptrCast(bus_ref));

        const frame = try allocator.alloc(u8, frameByteLen(info.width, info.height));

        var argc: c_int = 0;
        var argv: [*c][*c]u8 = null;
        c.pw_init(&argc, @ptrCast(&argv));

        const loop = c.pw_main_loop_new(null) orelse {
            allocator.free(frame);
            c.pw_deinit();
            return error.CaptureFailed;
        };

        self.* = .{
            .allocator = allocator,
            .loop = loop,
            .node_id = info.node_id,
            .width = info.width,
            .height = info.height,
            .stream = null,
            .bus = bus_ref,
            .mt = undefined,
            .frame = frame,
            .has_frame = false,
            .stop_flag = false,
            .debug_log_count = 0,
            .store_logged = false,
            .thread = undefined,
            .thread_spawned = false,
        };

        if (c.pthread_mutex_init(&self.mt, null) != 0) {
            allocator.free(frame);
            _ = c.pw_main_loop_destroy(loop);
            c.pw_deinit();
            return error.CaptureFailed;
        }

        self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch |err| {
            _ = c.pthread_mutex_destroy(&self.mt);
            allocator.free(frame);
            _ = c.pw_main_loop_destroy(loop);
            c.pw_deinit();
            return err;
        };
        self.thread_spawned = true;

        active = self;
    }

    pub fn stop() void {
        const self = active orelse return;

        _ = c.pthread_mutex_lock(&self.mt);
        self.stop_flag = true;
        _ = c.pthread_mutex_unlock(&self.mt);

        if (self.loop) |l| _ = c.pw_main_loop_quit(l);
        if (self.thread_spawned) self.thread.?.join();

        _ = c.pthread_mutex_destroy(&self.mt);
        c.pw_deinit();
        self.allocator.free(self.frame);
        if (self.bus) |b| c.g_object_unref(@ptrCast(b));
        self.allocator.destroy(self);
        active = null;
    }

    /// Return the most recent full-monitor frame as a tightly-packed BGRA
    /// ImageBuffer. Blocks briefly for the very first frame after start.
    pub fn grab(allocator: Allocator) !ImageBuffer {
        const self = active orelse return error.CaptureFailed;

        var waited_ms: u32 = 0;
        while (true) {
            _ = c.pthread_mutex_lock(&self.mt);
            if (debug() and (waited_ms == 0 or waited_ms % 500 == 0 or self.has_frame)) {
                std.debug.print("[screencast] grab poll has_frame={} waited={d}ms\n", .{ self.has_frame, waited_ms });
            }
            if (self.has_frame) {
                if (debug()) std.debug.print("[screencast] grab got frame\n", .{});
                const data = allocator.alloc(u8, self.frame.len) catch |err| {
                    _ = c.pthread_mutex_unlock(&self.mt);
                    return err;
                };
                @memcpy(data, self.frame);
                const w = self.width;
                const h = self.height;
                _ = c.pthread_mutex_unlock(&self.mt);
                return ImageBuffer{
                    .data = data,
                    .width = w,
                    .height = h,
                    .stride = w * 4,
                    .format = .XRGB8888,
                    .owned = true,
                };
            }
            const should_stop = self.stop_flag;
            _ = c.pthread_mutex_unlock(&self.mt);

            if (should_stop or waited_ms >= FIRST_FRAME_TIMEOUT_MS) return error.CaptureFailed;
            _ = c.poll(null, 0, 10);
            waited_ms += 10;
        }
    }
};

fn frameByteLen(width: u32, height: u32) usize {
    return @as(usize, width) * @as(usize, height) * 4;
}

/// Copy `height` rows of `width` 32-bit pixels from a source with `src_stride`
/// byte stride into a tightly-packed `dst`. Bounds-safe: stops early on a short
/// buffer rather than overflowing.
fn copyStrided(dst: []u8, src: []const u8, src_stride: usize, width: u32, height: u32) void {
    const row = @as(usize, width) * 4;
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const so = @as(usize, y) * src_stride;
        const dof = @as(usize, y) * row;
        if (so + row > src.len or dof + row > dst.len) return;
        @memcpy(dst[dof..][0..row], src[so..][0..row]);
    }
}

// ---- PipeWire thread ----

fn threadMain(self: *Screencast) void {
    const loop = self.loop.?;

    const context = c.pw_context_new(c.pw_main_loop_get_loop(loop), null, 0) orelse {
        log("pw_context_new failed");
        return;
    };
    defer c.pw_context_destroy(context);

    const core = c.pw_context_connect(context, null, 0) orelse {
        log("pw_context_connect failed");
        return;
    };
    defer _ = c.pw_core_disconnect(core);

    const props = buildStreamProps() orelse {
        log("buildStreamProps failed");
        return;
    };

    const stream = c.pw_stream_new(core, "pinshot-capture", props) orelse {
        c.pw_properties_free(props);
        log("pw_stream_new failed");
        return;
    };
    self.stream = stream;
    defer {
        _ = c.pw_stream_disconnect(stream);
        c.pw_stream_destroy(stream);
        self.stream = null;
    }

    var hook: c.struct_spa_hook = undefined;
    c.pw_stream_add_listener(stream, &hook, &stream_events, @ptrCast(self));

    const dir: c_uint = @intCast(c.SPA_DIRECTION_INPUT);
    const flags: c_uint = @intCast(c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS);
    if (debug()) std.debug.print("[screencast] connecting to target node id={d}\n", .{self.node_id});
    if (c.pw_stream_connect(stream, dir, self.node_id, flags, null, 0) < 0) {
        log("pw_stream_connect failed");
        return;
    }

    _ = c.pw_main_loop_run(loop);
}

fn onStreamDestroy(data: ?*anyopaque) callconv(.c) void {
    _ = data;
}

fn onStreamStateChanged(data: ?*anyopaque, old: c_int, state: c_int, pwerr: [*c]const u8) callconv(.c) void {
    _ = data;
    if (debug()) std.debug.print("[screencast] state {d} -> {d} err='{s}'\n", .{ old, state, if (pwerr == null) "" else std.mem.span(pwerr) });
}

fn onStreamProcess(data: ?*anyopaque) callconv(.c) void {
    const self: *Screencast = @ptrCast(@alignCast(data));
    const stream = self.stream orelse return;

    const pw_buf = c.pw_stream_dequeue_buffer(stream) orelse return;
    defer _ = c.pw_stream_queue_buffer(stream, pw_buf);

    const spa_buf_ptr = pw_buf.*.buffer orelse return; // [*c]struct_spa_buffer
    const sb = spa_buf_ptr.*;

    const log_this = debug() and self.debug_log_count < 4;
    if (log_this) {
        self.debug_log_count += 1;
        std.debug.print("[screencast] process n_datas={d}\n", .{sb.n_datas});
    }

    var i: u32 = 0;
    while (i < sb.n_datas) : (i += 1) {
        const d = &sb.datas[i]; // *struct_spa_data
        const chunk_ptr = d.chunk orelse continue; // [*c]struct_spa_chunk
        const chunk = chunk_ptr.*;
        if (log_this) {
            std.debug.print("[screencast]   data[{d}] type={d} flags={d} fd={d} mapoffset={d} maxsize={d} data_ptr={} chunk.size={d} stride={d} offset={d}\n", .{
                i,
                d.type,
                d.flags,
                d.fd,
                d.mapoffset,
                d.maxsize,
                d.data != null,
                chunk.size,
                chunk.stride,
                chunk.offset,
            });
        }
        if (chunk.size == 0) continue;

        if (d.data) |mapped| {
            if (log_this) std.debug.print("[screencast]   -> memfd/mapped path\n", .{});
            storeFrame(self, @ptrCast(mapped), chunk.offset, chunk.size, chunk.stride);
            return;
        }

        // Some sources hand us a dmabuf fd rather than a mapped pointer. A
        // plain mmap works for CPU-mappable buffers; a GPU dmabuf may not.
        if (d.fd >= 0 and d.maxsize > 0) {
            const p = c.mmap(null, d.maxsize, c.PROT_READ, c.MAP_SHARED, @intCast(d.fd), d.mapoffset);
            if (p != c.MAP_FAILED) {
                if (log_this) std.debug.print("[screencast]   -> mmap(fd) ok\n", .{});
                storeFrame(self, @ptrCast(p), chunk.offset, chunk.size, chunk.stride);
                _ = c.munmap(p, d.maxsize);
                return;
            } else if (log_this) {
                std.debug.print("[screencast]   -> mmap(fd) FAILED (dmabuf not CPU-mappable)\n", .{});
            }
        }
    }
}

fn storeFrame(self: *Screencast, base: [*]const u8, offset: u32, size: u32, stride: i32) void {
    const src = (base + offset)[0..size];
    const rstride: usize = if (stride > 0) @intCast(stride) else @as(usize, self.width) * 4;

    _ = c.pthread_mutex_lock(&self.mt);
    copyStrided(self.frame, src, rstride, self.width, self.height);
    self.has_frame = true;
    if (debug() and !self.store_logged) {
        self.store_logged = true;
        std.debug.print("[screencast] storeFrame stored first frame {d}x{d} stride={d}\n", .{ self.width, self.height, rstride });
    }
    _ = c.pthread_mutex_unlock(&self.mt);
}

fn onStreamParamChanged(data: ?*anyopaque, id: u32, param: [*c]const c.struct_spa_pod) callconv(.c) void {
    _ = data;
    _ = param;
    if (debug()) std.debug.print("[screencast] param changed id={d}\n", .{id});
}

const stream_events = c.struct_pw_stream_events{
    .version = @intCast(c.PW_VERSION_STREAM_EVENTS),
    .destroy = onStreamDestroy,
    .state_changed = onStreamStateChanged,
    .process = onStreamProcess,
    .param_changed = onStreamParamChanged,
};

/// Build stream properties via a non-varargs spa_dict (avoids Zig's C varargs
/// edge cases with \c pw_properties_new).
fn buildStreamProps() ?*c.struct_pw_properties {
    const items = [_]c.struct_spa_dict_item{
        .{ .key = c.PW_KEY_MEDIA_TYPE, .value = "Video" },
        .{ .key = c.PW_KEY_MEDIA_CATEGORY, .value = "Capture" },
        .{ .key = c.PW_KEY_MEDIA_ROLE, .value = "Screen" },
    };
    const dict = c.struct_spa_dict{
        .flags = 0,
        .n_items = @intCast(items.len),
        .items = @as([*c]const c.struct_spa_dict_item, @ptrCast(&items)),
    };
    return c.pw_properties_new_dict(&dict);
}

// ---- XDG ScreenCast portal ----

const SessionInfo = struct { node_id: u32, width: u32, height: u32 };

fn portalSession(allocator: Allocator) !struct { bus: ?*c.GDBusConnection, info: SessionInfo } {
    var err: ?*c.GError = null;

    const bus = c.g_bus_get_sync(c.G_BUS_TYPE_SESSION, null, @ptrCast(&err));
    if (bus == null) {
        reportGError("g_bus_get_sync", err);
        return error.PortalCaptureFailed;
    }

    const proxy = c.g_dbus_proxy_new_sync(
        bus,
        @intCast(c.G_DBUS_PROXY_FLAGS_NONE),
        null,
        PORTAL_NAME,
        PORTAL_PATH,
        SCREENCAST_IFACE,
        null,
        @ptrCast(&err),
    );
    if (proxy == null) {
        reportGError("g_dbus_proxy_new_sync", err);
        return error.PortalCaptureFailed;
    }
    defer c.g_object_unref(@ptrCast(proxy));

    const token = try std.fmt.allocPrint(allocator, "pinshot_{d}_{d}", .{ std.os.linux.getpid(), monotonicMicros() });
    defer allocator.free(token);
    // Each portal request needs a unique handle token, otherwise their request
    // object paths collide.
    const create_token = try std.fmt.allocPrint(allocator, "{s}_c", .{token});
    defer allocator.free(create_token);
    const select_token = try std.fmt.allocPrint(allocator, "{s}_s", .{token});
    defer allocator.free(select_token);
    const start_token = try std.fmt.allocPrint(allocator, "{s}_t", .{token});
    defer allocator.free(start_token);

    // 1. CreateSession
    const cs_children = getCreateSessionChildren(create_token);
    const session_results = try portalCall(proxy, bus, "CreateSession", &cs_children);
    defer c.g_variant_unref(session_results);
    const session_handle = try dictGetOwnedString(session_results, "session_handle", allocator);
    defer allocator.free(session_handle);

    // 2. SelectSources (MONITOR, cursor hidden)
    const ss_children = getSelectSourcesChildren(session_handle, select_token);
    const select_results = try portalCall(proxy, bus, "SelectSources", &ss_children);
    defer c.g_variant_unref(select_results);

    // 3. Start
    const st_children = getStartChildren(session_handle, start_token);
    const start_results = try portalCall(proxy, bus, "Start", &st_children);
    defer c.g_variant_unref(start_results);

    return .{ .bus = bus, .info = try parseStreams(start_results) };
}

/// Perform a portal method call and return the `a{sv}` response results on
/// success (code 0). The returned GVariant owns a reference.
fn portalCall(proxy: [*c]c.GDBusProxy, bus: ?*c.GDBusConnection, method: [*:0]const u8, children: []const ?*c.GVariant) !?*c.GVariant {
    var err: ?*c.GError = null;

    const params = c.g_variant_new_tuple(@ptrCast(children.ptr), @intCast(children.len));
    _ = c.g_variant_ref_sink(params);

    const reply = c.g_dbus_proxy_call_sync(
        proxy,
        method,
        params,
        @intCast(c.G_DBUS_CALL_FLAGS_NONE),
        -1,
        null,
        @ptrCast(&err),
    );
    c.g_variant_unref(params);
    if (reply == null) {
        reportGError(std.mem.span(method), err);
        return error.PortalCaptureFailed;
    }
    defer c.g_variant_unref(reply);

    // reply type "(o)": the request object path.
    const handle_v = c.g_variant_get_child_value(reply, 0);
    const req_path = c.g_variant_get_string(handle_v, null);
    const req_path_owned = std.heap.page_allocator.dupe(u8, std.mem.span(req_path)) catch {
        c.g_variant_unref(handle_v);
        return error.OutOfMemory;
    };
    defer std.heap.page_allocator.free(req_path_owned);
    c.g_variant_unref(handle_v);

    const state = std.heap.page_allocator.create(ResponseState) catch return error.OutOfMemory;
    defer std.heap.page_allocator.destroy(state);
    state.* = .{
        .loop = null,
        .results = null,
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
        onPortalResponse,
        @ptrCast(state),
        null,
    );
    defer c.g_dbus_connection_signal_unsubscribe(bus, sub_id);

    const timeout_id = c.g_timeout_add(TIMEOUT_MS, onResponseTimeout, @ptrCast(state));
    c.g_main_loop_run(state.loop);
    if (!state.timed_out) _ = c.g_source_remove(timeout_id);

    if (state.timed_out) {
        log("ScreenCast portal call timed out");
        return error.PortalCaptureFailed;
    }
    if (state.response != 0) {
        if (debug()) std.debug.print("[screencast] portal call '{s}' rejected: {d}\n", .{ std.mem.span(method), state.response });
        return error.PortalCaptureFailed;
    }
    return state.results orelse error.PortalCaptureFailed;
}

const ResponseState = struct {
    loop: ?*c.GMainLoop,
    results: ?*c.GVariant,
    response: u32,
    done: bool,
    timed_out: bool,
};

fn onPortalResponse(
    _: ?*c.GDBusConnection,
    _: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
    parameters: ?*c.GVariant,
    user_data: c.gpointer,
) callconv(.c) void {
    const state: *ResponseState = @ptrCast(@alignCast(user_data));

    const child0 = c.g_variant_get_child_value(parameters, 0);
    state.response = c.g_variant_get_uint32(child0);
    c.g_variant_unref(child0);

    state.results = c.g_variant_get_child_value(parameters, 1); // new ref

    state.done = true;
    c.g_main_loop_quit(state.loop);
}

fn onResponseTimeout(user_data: c.gpointer) callconv(.c) c_int {
    const state: *ResponseState = @ptrCast(@alignCast(user_data));
    state.timed_out = true;
    c.g_main_loop_quit(state.loop);
    return 0;
}

// ---- GVariant helpers (no varargs) ----

fn dictAdd(b: *c.GVariantBuilder, key: [*c]const u8, value: ?*c.GVariant) void {
    c.g_variant_builder_add_value(b, c.g_variant_new_dict_entry(
        c.g_variant_new_string(key),
        c.g_variant_new_variant(value),
    ));
}

fn getCreateSessionChildren(token: []const u8) [1]?*c.GVariant {
    const session_token = std.fmt.allocPrint(std.heap.page_allocator, "{s}_session", .{token}) catch return .{null};
    defer std.heap.page_allocator.free(session_token);

    const ty = c.g_variant_type_new("a{sv}") orelse return .{null};
    var b: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&b, ty);
    dictAdd(&b, "handle_token", c.g_variant_new_string(@ptrCast(token.ptr)));
    dictAdd(&b, "session_handle_token", c.g_variant_new_string(@ptrCast(session_token.ptr)));
    const options = c.g_variant_builder_end(&b);
    c.g_variant_type_free(ty);
    return .{options};
}

fn getSelectSourcesChildren(session: [:0]const u8, token: []const u8) [2]?*c.GVariant {
    const ty = c.g_variant_type_new("a{sv}") orelse return .{ null, null };
    var b: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&b, ty);
    dictAdd(&b, "types", c.g_variant_new_uint32(SOURCE_TYPE_MONITOR));
    dictAdd(&b, "multiple", c.g_variant_new_boolean(0));
    dictAdd(&b, "cursor_mode", c.g_variant_new_uint32(CURSOR_MODE_HIDDEN));
    dictAdd(&b, "handle_token", c.g_variant_new_string(@ptrCast(token.ptr)));
    const options = c.g_variant_builder_end(&b);
    c.g_variant_type_free(ty);
    return .{ c.g_variant_new_object_path(session.ptr), options };
}

fn getStartChildren(session: [:0]const u8, token: []const u8) [3]?*c.GVariant {
    const ty = c.g_variant_type_new("a{sv}") orelse return .{ null, null, null };
    var b: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&b, ty);
    dictAdd(&b, "handle_token", c.g_variant_new_string(@ptrCast(token.ptr)));
    const options = c.g_variant_builder_end(&b);
    c.g_variant_type_free(ty);
    return .{ c.g_variant_new_object_path(session.ptr), c.g_variant_new_string(""), options };
}

/// Return an owned GVariant reference to the unwrapped value for `key` in an
/// `a{sv}` dict, or null.
fn dictGetValue(dict: ?*c.GVariant, key: []const u8) ?*c.GVariant {
    const n: c_ulong = c.g_variant_n_children(dict);
    var i: c_ulong = 0;
    while (i < n) : (i += 1) {
        const entry = c.g_variant_get_child_value(dict, i); // {sv}
        const k = c.g_variant_get_child_value(entry, 0); // s
        const ks = c.g_variant_get_string(k, null);
        const match = std.mem.eql(u8, std.mem.span(ks), key);
        const entry_value = c.g_variant_get_child_value(entry, 1); // v
        const value: ?*c.GVariant = if (match) c.g_variant_get_variant(entry_value) else null;
        c.g_variant_unref(entry_value);
        c.g_variant_unref(k);
        c.g_variant_unref(entry);
        if (match) return value;
    }
    return null;
}

fn dictGetOwnedString(dict: ?*c.GVariant, key: []const u8, allocator: Allocator) ![:0]u8 {
    const v = dictGetValue(dict, key) orelse return error.PortalCaptureFailed;
    defer c.g_variant_unref(v);
    const s = c.g_variant_get_string(v, null);
    const span = std.mem.span(s);
    const out = try allocator.allocSentinel(u8, span.len, 0);
    @memcpy(out[0..span.len], span);
    return out;
}

fn variantTypeIs(v: ?*c.GVariant, type_str: [*:0]const u8) bool {
    const ty = c.g_variant_type_new(type_str) orelse return false;
    defer c.g_variant_type_free(ty);
    return c.g_variant_is_of_type(v, ty) != 0;
}

/// Best-effort numeric -> u32, handling the common D-Bus integer/string forms
/// without triggering g_variant_get_* type assertions.
fn variantToU32(v: ?*c.GVariant) ?u32 {
    if (variantTypeIs(v, "t")) return @intCast(c.g_variant_get_uint64(v));
    if (variantTypeIs(v, "u")) return c.g_variant_get_uint32(v);
    if (variantTypeIs(v, "x")) return @intCast(c.g_variant_get_int64(v));
    if (variantTypeIs(v, "i")) return @intCast(c.g_variant_get_int32(v));
    if (variantTypeIs(v, "s")) {
        const s = c.g_variant_get_string(v, null);
        return std.fmt.parseInt(u32, std.mem.span(s), 10) catch null;
    }
    if (debug()) {
        const ts = c.g_variant_get_type_string(v);
        std.debug.print("[screencast] unexpected value type '{s}'\n", .{std.mem.span(ts)});
    }
    return null;
}

fn dictGetNodeId(dict: ?*c.GVariant) ?u32 {
    if (dictGetValue(dict, "node_id")) |v| {
        defer c.g_variant_unref(v);
        if (variantToU32(v)) |id| return id;
    }
    if (dictGetValue(dict, "id")) |v| {
        defer c.g_variant_unref(v);
        if (variantToU32(v)) |id| return id;
    }
    return null;
}

fn dictGetII(dict: ?*c.GVariant, key: []const u8) ?struct { x: i32, y: i32 } {
    const v = dictGetValue(dict, key) orelse return null;
    defer c.g_variant_unref(v);
    const xv = c.g_variant_get_child_value(v, 0);
    const yv = c.g_variant_get_child_value(v, 1);
    const x = c.g_variant_get_int32(xv);
    const y = c.g_variant_get_int32(yv);
    c.g_variant_unref(xv);
    c.g_variant_unref(yv);
    return .{ .x = x, .y = y };
}

fn parseStreams(results: ?*c.GVariant) !SessionInfo {
    const streams = dictGetValue(results, "streams") orelse return error.PortalCaptureFailed;
    defer c.g_variant_unref(streams);

    if (debug()) {
        const dump = c.g_variant_print(streams, 1);
        if (dump != null) {
            std.debug.print("[screencast] streams: {s}\n", .{std.mem.span(@as([*c]const u8, @ptrCast(dump)))});
            c.g_free(@ptrCast(dump));
        }
    }

    const n: c_ulong = c.g_variant_n_children(streams);
    if (n == 0) return error.PortalCaptureFailed;

    // Take the first stream (single-monitor case; multi-monitor mapping is a
    // follow-up).
    const entry = c.g_variant_get_child_value(streams, 0); // (u a{sv})
    const tuple_id = c.g_variant_get_child_value(entry, 0); // u = PipeWire node id
    const props = c.g_variant_get_child_value(entry, 1); // a{sv}
    c.g_variant_unref(entry);

    // The PipeWire node id is the tuple's first element; the props "id" is a
    // per-source string on some portals, so only fall back to it if the tuple
    // id is not numeric.
    const node_id = variantToU32(tuple_id) orelse dictGetNodeId(props) orelse {
        c.g_variant_unref(tuple_id);
        c.g_variant_unref(props);
        return error.PortalCaptureFailed;
    };
    c.g_variant_unref(tuple_id);
    const size = dictGetII(props, "size");
    const width: u32 = if (size) |s| @intCast(@max(0, s.x)) else 0;
    const height: u32 = if (size) |s| @intCast(@max(0, s.y)) else 0;
    c.g_variant_unref(props);

    if (width == 0 or height == 0) return error.PortalCaptureFailed;
    return .{ .node_id = node_id, .width = width, .height = height };
}

fn reportGError(where: []const u8, err: ?*c.GError) void {
    if (err) |e| {
        std.debug.print("pinshot screencast: {s} failed: {s}\n", .{ where, std.mem.span(@as([*c]const u8, @ptrCast(e.message))) });
        c.g_error_free(e);
    } else {
        std.debug.print("pinshot screencast: {s} failed\n", .{where});
    }
}

fn monotonicMicros() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @bitCast(ts.tv_sec)) * 1_000_000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000;
}

fn debug() bool {
    const e = std.c.getenv("PINSHOT_DEBUG_SCREENCAST") orelse return false;
    return std.mem.span(e).len != 0;
}

fn log(msg: []const u8) void {
    std.debug.print("pinshot screencast: {s}\n", .{msg});
}

// ---- Tests ----

test "copyStrided packs rows with padding" {
    // 3x2 BGRA pixels, source stride = 4 pixels (one pad column).
    const width: u32 = 3;
    const height: u32 = 2;
    const src_stride: usize = 4 * 4;
    const src: [2 * 16]u8 = src: {
        var a: [2 * 16]u8 = undefined;
        for (0..height) |y| {
            for (0..width) |x| {
                const si = y * src_stride + x * 4;
                for (0..4) |b| a[si + b] = @intCast((y * width + x) * 10 + b);
            }
        }
        break :src a;
    };
    var dst: [width * height * 4]u8 = undefined;
    copyStrided(dst[0..], src[0..], src_stride, width, height);
    for (0..height) |y| {
        for (0..width) |x| {
            const di = (y * width + x) * 4;
            for (0..4) |b| {
                try std.testing.expectEqual(@as(u8, @intCast((y * width + x) * 10 + b)), dst[di + b]);
            }
        }
    }
}

test "copyStrided clamps short buffers without overflow" {
    var dst: [8]u8 = @splat(0);
    const src: [8]u8 = @splat(1);
    // width=4 -> 16 bytes/row, but only 8-byte buffers: must not write past end.
    copyStrided(dst[0..], src[0..], 4, 4, 2);
}

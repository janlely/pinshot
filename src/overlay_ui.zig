const std = @import("std");
const c = @import("c");
const types = @import("types.zig");
const wayland_mod = @import("wayland.zig");
const capture_mod = @import("capture.zig");
const stitch = @import("stitch.zig");

const WaylandConnection = wayland_mod.WaylandConnection;

const State = enum { Idle, Selecting, Annotating, ScrollingCapture, Done };
const Action = enum { None, Save, Copy, ScrollSS, Cancel };
const BtnRect = struct { x: f64, y: f64, w: f64, h: f64 };

pub const SelectionOverlay = struct {
    conn: *WaylandConnection,
    surface: ?*c.wl_surface,
    layer_surface: ?*c.struct_zwlr_layer_surface_v1,
    shm_pool: ?*c.wl_shm_pool,
    buffers: [2]ShmSlot,
    current_buffer: u32,
    cairo_surface: ?*c.cairo_surface_t,
    cairo_cr: ?*c.cairo_t,
    pointer: ?*c.wl_pointer,
    keyboard: ?*c.wl_keyboard,
    width: i32,
    height: i32,
    state: State,
    pending_action: Action,
    sel_start_x: f64,
    sel_start_y: f64,
    sel_end_x: f64,
    sel_end_y: f64,
    pointer_x: f64,
    pointer_y: f64,
    should_close: bool,
    configured: bool,
    dirty: bool,
    allocator: std.mem.Allocator,
    btn_rects: [4]BtnRect,
    frame_count: u32,
    accumulated: ?types.ImageBuffer,
    stitch_results: ?std.ArrayList(types.OverlapResult),
    last_result: ?types.OverlapResult,
    last_confident: bool,
    pending_capture: bool,
    first_capture_done: bool,

    const ShmSlot = struct { buffer: ?*c.wl_buffer, data: []u8, size: usize };
    const BTN_W: f64 = 80;
    const BTN_H: f64 = 32;
    const BTN_GAP: f64 = 6;
    const TOOLBAR_PAD: f64 = 8;

    pub fn init(conn: *WaylandConnection, allocator: std.mem.Allocator) SelectionOverlay {
        return .{
            .conn = conn, .surface = null, .layer_surface = null, .shm_pool = null,
            .buffers = [_]ShmSlot{.{ .buffer = null, .data = &.{}, .size = 0 }, .{ .buffer = null, .data = &.{}, .size = 0 }},
            .current_buffer = 0, .cairo_surface = null, .cairo_cr = null, .pointer = null, .keyboard = null,
            .width = 0, .height = 0, .state = .Idle, .pending_action = .None,
            .sel_start_x = 0, .sel_start_y = 0, .sel_end_x = 0, .sel_end_y = 0,
            .pointer_x = 0, .pointer_y = 0,
            .btn_rects = std.mem.zeroes([4]BtnRect),
            .frame_count = 0,
            .accumulated = null, .stitch_results = null, .last_result = null,
            .last_confident = false, .pending_capture = false, .first_capture_done = false,
            .should_close = false, .configured = false, .dirty = true, .allocator = allocator,
        };
    }

    pub fn deinit(self: *SelectionOverlay) void {
        self.disposeAccumulated();
        if (self.cairo_cr) |cr| c.cairo_destroy(cr);
        if (self.cairo_surface) |cs| c.cairo_surface_destroy(cs);
        for (&self.buffers) |*slot| { if (slot.buffer) |b| c.wl_buffer_destroy(b); slot.buffer = null; }
        if (self.buffers[0].data.len > 0) { _ = c.munmap(self.buffers[0].data.ptr, self.buffers[0].size * 2); }
        if (self.shm_pool) |p| c.wl_shm_pool_destroy(p);
        if (self.pointer) |p| c.wl_pointer_destroy(p);
        if (self.keyboard) |k| c.wl_keyboard_destroy(k);
        if (self.layer_surface) |ls| c.zwlr_layer_surface_v1_destroy(ls);
        if (self.surface) |s| c.wl_surface_destroy(s);
    }

    pub fn run(self: *SelectionOverlay) !?types.Rect {
        try self.createLayerSurface();
        try self.setupPointer();
        try self.setupKeyboard();
        try self.conn.roundtrip();
        try self.allocBuffers();
        while (!self.should_close and self.state != .Done) {
            if (self.dirty) {
                self.render();
                self.dirty = false;
            }
            // Pending scroll-frame capture, issued between event bursts so
            // the just-moved content (and our freshly committed repaint) is
            // what gets screenshotted.
            if (self.pending_capture and self.state == .ScrollingCapture) {
                self.pending_capture = false;
                self.captureAndStitch();
            }
            if (c.wl_display_dispatch(self.conn.display) < 0) return error.WaylandConnectionFailed;
        }
        if (self.state == .Done and self.pending_action != .Cancel) return self.getSelection();
        return null;
    }

    pub fn getSelection(self: *SelectionOverlay) ?types.Rect {
        const x: i32 = @intFromFloat(@min(self.sel_start_x, self.sel_end_x));
        const y: i32 = @intFromFloat(@min(self.sel_start_y, self.sel_end_y));
        const w: i32 = @intFromFloat(@abs(self.sel_end_x - self.sel_start_x));
        const h: i32 = @intFromFloat(@abs(self.sel_end_y - self.sel_start_y));
        if (w < 5 or h < 5) return null;
        return types.Rect.init(x, y, w, h);
    }

    pub fn getAction(self: *SelectionOverlay) Action { return self.pending_action; }
    pub fn getResultImage(self: *SelectionOverlay) ?types.ImageBuffer { return self.accumulated; }
    pub fn getStitchResults(self: *SelectionOverlay) []types.OverlapResult {
        return if (self.stitch_results) |r| r.items else &[_]types.OverlapResult{};
    }

    // ---- Setup ----
    fn createLayerSurface(self: *SelectionOverlay) !void {
        self.surface = c.wl_compositor_create_surface(self.conn.compositor);
        self.layer_surface = c.zwlr_layer_shell_v1_get_layer_surface(self.conn.layer_shell, self.surface, self.conn.output, c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, "pinshot-overlay");
        c.zwlr_layer_surface_v1_set_anchor(self.layer_surface, c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
        c.zwlr_layer_surface_v1_set_exclusive_zone(self.layer_surface, -1);
        c.zwlr_layer_surface_v1_set_keyboard_interactivity(self.layer_surface, 1);
        _ = c.zwlr_layer_surface_v1_add_listener(self.layer_surface, &layerListener, self);
        c.wl_surface_commit(self.surface);
        while (!self.configured) { if (c.wl_display_dispatch(self.conn.display) < 0) return error.WaylandConnectionFailed; }
    }
    fn setupPointer(self: *SelectionOverlay) !void {
        if (self.conn.seat == null) return;
        self.pointer = c.wl_seat_get_pointer(self.conn.seat);
        _ = c.wl_pointer_add_listener(self.pointer, &pointerListener, self);
    }
    fn setupKeyboard(self: *SelectionOverlay) !void {
        if (self.conn.seat == null) return;
        self.keyboard = c.wl_seat_get_keyboard(self.conn.seat);
        _ = c.wl_keyboard_add_listener(self.keyboard, &keyboardListener, self);
    }

    // ---- SHM ----
    fn allocBuffers(self: *SelectionOverlay) !void {
        const stride = self.width * 4;
        const buf_size: usize = @intCast(stride * self.height);
        const pool_size = buf_size * 2;
        const fd = c.memfd_create("pinshot-buf", c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
        if (fd < 0) return error.OutOfMemory;
        if (c.ftruncate(fd, @intCast(pool_size)) < 0) { _ = c.close(fd); return error.OutOfMemory; }
        self.shm_pool = c.wl_shm_create_pool(self.conn.shm, fd, @intCast(pool_size));
        const data = c.mmap(null, pool_size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        if (data == c.MAP_FAILED) { _ = c.close(fd); return error.OutOfMemory; }
        const full: [*]u8 = @ptrCast(data);
        for (0..2) |i| {
            const offset: usize = i * buf_size;
            self.buffers[i].buffer = c.wl_shm_pool_create_buffer(self.shm_pool, @intCast(offset), self.width, self.height, stride, c.WL_SHM_FORMAT_ARGB8888);
            self.buffers[i].data = full[offset..][0..buf_size];
            self.buffers[i].size = buf_size;
        }
        _ = c.close(fd);
    }

    // ---- Rendering ----
    fn render(self: *SelectionOverlay) void {
        const slot = &self.buffers[self.current_buffer];
        const stride = self.width * 4;
        if (self.cairo_surface) |cs| c.cairo_surface_destroy(cs);
        if (self.cairo_cr) |cr| c.cairo_destroy(cr);
        self.cairo_surface = c.cairo_image_surface_create_for_data(slot.data.ptr, c.CAIRO_FORMAT_ARGB32, self.width, self.height, stride);
        self.cairo_cr = c.cairo_create(self.cairo_surface);
        const cr = self.cairo_cr;

        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.45);
        c.cairo_paint(cr);

        if (self.state == .Selecting or self.state == .Annotating or self.state == .ScrollingCapture) {
            const sx = @min(self.sel_start_x, self.sel_end_x);
            const sy = @min(self.sel_start_y, self.sel_end_y);
            const sw = @abs(self.sel_end_x - self.sel_start_x);
            const sh = @abs(self.sel_end_y - self.sel_start_y);

            if (sw > 0 and sh > 0) {
                c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
                c.cairo_rectangle(cr, sx, sy, sw, sh);
                c.cairo_fill(cr);
                c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

                if (self.state == .ScrollingCapture) {
                    // Solid 2px border: captureRegionContent() crops this ring
                    // out of every frame so it never leaks into the stitch.
                    c.cairo_set_source_rgba(cr, 1.0, 0.55, 0.0, 0.95);
                    c.cairo_set_line_width(cr, 2);
                    c.cairo_rectangle(cr, sx, sy, sw, sh);
                    c.cairo_stroke(cr);
                } else {
                    c.cairo_set_source_rgba(cr, 1, 1, 1, 0.85);
                    c.cairo_set_line_width(cr, 2);
                    c.cairo_rectangle(cr, sx, sy, sw, sh);
                    c.cairo_stroke(cr);
                    c.cairo_set_source_rgba(cr, 0.2, 0.6, 1.0, 0.7);
                    c.cairo_set_line_width(cr, 1);
                    c.cairo_set_dash(cr, &[_]f64{ 5, 5 }, 2, 0);
                    c.cairo_rectangle(cr, sx + 1, sy + 1, sw - 2, sh - 2);
                    c.cairo_stroke(cr);
                    _ = c.cairo_set_dash(cr, null, 0, 0);
                }
            }

            if (self.state == .Annotating) self.renderToolbar(cr, sx, sy, sw, sh);
            if (self.state == .ScrollingCapture) self.renderStrip(cr, sx, sy, sw, sh);
        }

        c.cairo_surface_flush(self.cairo_surface);
        c.cairo_destroy(cr); self.cairo_cr = null;
        c.cairo_surface_destroy(self.cairo_surface); self.cairo_surface = null;
        c.wl_surface_attach(self.surface, slot.buffer, 0, 0);
        c.wl_surface_damage_buffer(self.surface, 0, 0, self.width, self.height);
        c.wl_surface_commit(self.surface);
        self.current_buffer = 1 - self.current_buffer;
    }

    fn renderToolbar(self: *SelectionOverlay, cr: ?*c.cairo_t, sx: f64, sy: f64, sw: f64, sh: f64) void {
        _ = sw;
        const total_w = 4 * BTN_W + 3 * BTN_GAP;
        const tb_x = sx;
        const tb_y = sy + sh + 8;
        c.cairo_set_source_rgba(cr, 0.15, 0.15, 0.15, 0.92);
        c.cairo_rectangle(cr, tb_x - TOOLBAR_PAD, tb_y - TOOLBAR_PAD, total_w + 2 * TOOLBAR_PAD, BTN_H + 2 * TOOLBAR_PAD);
        _ = c.cairo_fill(cr);
        const specs = [_]struct { label: []const u8, color: [3]f64 }{
            .{ .label = "Save", .color = .{ 0.3, 0.7, 0.3 } },
            .{ .label = "Copy", .color = .{ 0.3, 0.5, 0.9 } },
            .{ .label = "Scroll", .color = .{ 0.9, 0.6, 0.2 } },
            .{ .label = "Close", .color = .{ 0.7, 0.3, 0.3 } },
        };
        self.btn_rects = [_]BtnRect{
            .{ .x = tb_x, .y = tb_y, .w = BTN_W, .h = BTN_H },
            .{ .x = tb_x + BTN_W + BTN_GAP, .y = tb_y, .w = BTN_W, .h = BTN_H },
            .{ .x = tb_x + 2 * (BTN_W + BTN_GAP), .y = tb_y, .w = BTN_W, .h = BTN_H },
            .{ .x = tb_x + 3 * (BTN_W + BTN_GAP), .y = tb_y, .w = BTN_W, .h = BTN_H },
        };
        for (specs, 0..) |spec, i| {
            const bx = tb_x + @as(f64, @floatFromInt(i)) * (BTN_W + BTN_GAP);
            c.cairo_set_source_rgba(cr, spec.color[0], spec.color[1], spec.color[2], 0.8);
            c.cairo_rectangle(cr, bx, tb_y, BTN_W, BTN_H);
            _ = c.cairo_fill(cr);
            c.cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
            c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
            c.cairo_set_font_size(cr, 13);
            var extents: c.cairo_text_extents_t = undefined;
            _ = c.cairo_text_extents(cr, spec.label.ptr, &extents);
            c.cairo_move_to(cr, bx + (BTN_W - extents.width) / 2.0 - extents.x_bearing, tb_y + (BTN_H - extents.height) / 2.0 - extents.y_bearing);
            _ = c.cairo_show_text(cr, spec.label.ptr);
        }
    }

    fn hitTestToolbar(self: *SelectionOverlay, px: f64, py: f64) Action {
        if (self.state != .Annotating) return .None;
        const actions = [_]Action{ .Save, .Copy, .ScrollSS, .Cancel };
        for (self.btn_rects, 0..) |r, i| { if (px >= r.x and px <= r.x + r.w and py >= r.y and py <= r.y + r.h) return actions[i]; }
        return .None;
    }

    /// Geometry of the scroll-capture strip (same layout as the MVP):
    /// buttons pinned below the selection at (sx, sy + sh + 8), the
    /// frame-count label above the selection. Both stay outside the
    /// selection content so frames are captured clean.
    fn stripGeom(self: *SelectionOverlay) struct { tb_x: f64, btn_y: f64, text_x: f64, text_y: f64 } {
        const sx = @min(self.sel_start_x, self.sel_end_x);
        const sy = @min(self.sel_start_y, self.sel_end_y);
        const sh = @abs(self.sel_end_y - self.sel_start_y);
        return .{
            .tb_x = sx,
            .btn_y = sy + sh + 8,
            .text_x = sx + 8,
            .text_y = @max(sy - 10, 20),
        };
    }

    fn renderStrip(self: *SelectionOverlay, cr: ?*c.cairo_t, sx: f64, sy: f64, sw: f64, sh: f64) void {
        _ = sx;
        _ = sy;
        _ = sw;
        _ = sh;
        const geo = self.stripGeom();
        const total_w = 3 * BTN_W + 2 * BTN_GAP;
        const tb_x = geo.tb_x;
        const tb_y = geo.btn_y;

        // Status line (MVP position): frame count label above the selection
        var status: [128]u8 = std.mem.zeroes([128]u8);
        const warn: []const u8 = if (self.last_result != null and !self.last_confident) "  ⚠ low overlap" else "";
        _ = std.fmt.bufPrint(&status, "frames {d} · {d}px{s}   (a=add · Enter=save · Esc=cancel)", .{
            self.frame_count,
            if (self.accumulated) |a| a.height else 0,
            warn,
        }) catch {};
        c.cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
        c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_NORMAL);
        c.cairo_set_font_size(cr, 14);
        c.cairo_move_to(cr, geo.text_x, geo.text_y);
        _ = c.cairo_show_text(cr, @ptrCast(status[0..].ptr));

        // Buttons: Add / Save / Cancel
        c.cairo_set_source_rgba(cr, 0.15, 0.15, 0.15, 0.92);
        c.cairo_rectangle(cr, tb_x - TOOLBAR_PAD, tb_y, total_w + 2 * TOOLBAR_PAD, BTN_H);
        _ = c.cairo_fill(cr);
        const specs = [_]struct { label: []const u8, color: [3]f64 }{
            .{ .label = "Add", .color = .{ 0.3, 0.5, 0.9 } },
            .{ .label = "Save", .color = .{ 0.3, 0.7, 0.3 } },
            .{ .label = "Cancel", .color = .{ 0.7, 0.3, 0.3 } },
        };
        self.btn_rects = [_]BtnRect{
            .{ .x = tb_x, .y = tb_y, .w = BTN_W, .h = BTN_H },
            .{ .x = tb_x + BTN_W + BTN_GAP, .y = tb_y, .w = BTN_W, .h = BTN_H },
            .{ .x = tb_x + 2 * (BTN_W + BTN_GAP), .y = tb_y, .w = BTN_W, .h = BTN_H },
            .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        };
        for (specs, 0..) |spec, i| {
            const bx = tb_x + @as(f64, @floatFromInt(i)) * (BTN_W + BTN_GAP);
            c.cairo_set_source_rgba(cr, spec.color[0], spec.color[1], spec.color[2], 0.8);
            c.cairo_rectangle(cr, bx, tb_y, BTN_W, BTN_H);
            _ = c.cairo_fill(cr);
            c.cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
            c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
            c.cairo_set_font_size(cr, 13);
            var extents: c.cairo_text_extents_t = undefined;
            _ = c.cairo_text_extents(cr, spec.label.ptr, &extents);
            c.cairo_move_to(cr, bx + (BTN_W - extents.width) / 2.0 - extents.x_bearing, tb_y + (BTN_H - extents.height) / 2.0 - extents.y_bearing);
            _ = c.cairo_show_text(cr, spec.label.ptr);
        }
    }

    fn hitTestStrip(self: *SelectionOverlay, px: f64, py: f64) Action {
        if (self.state != .ScrollingCapture) return .None;
        const actions = [_]Action{ .ScrollSS, .Save, .Cancel };
        for (self.btn_rects[0..3], 0..) |r, i| {
            if (px >= r.x and px <= r.x + r.w and py >= r.y and py <= r.y + r.h) return actions[i];
        }
        return .None;
    }

    fn stripRects(self: *SelectionOverlay) [3]struct { x: i32, y: i32, w: i32, h: i32 } {
        const geo = self.stripGeom();
        const bx: i32 = @intFromFloat(geo.tb_x);
        const by: i32 = @intFromFloat(geo.btn_y);
        const bw: i32 = @intFromFloat(BTN_W);
        const bh: i32 = @intFromFloat(BTN_H);
        const gap: i32 = @intFromFloat(BTN_GAP);
        return .{
            .{ .x = bx, .y = by, .w = bw, .h = bh },
            .{ .x = bx + bw + gap, .y = by, .w = bw, .h = bh },
            .{ .x = bx + 2 * (bw + gap), .y = by, .w = bw, .h = bh },
        };
    }

    // ---- Input regions for scroll mode ----
    fn setStripInputRegion(self: *SelectionOverlay) void {
        const region = c.wl_compositor_create_region(self.conn.compositor);
        const rects = self.stripRects();
        for (rects) |r| {
            const pad: i32 = @intFromFloat(TOOLBAR_PAD);
            c.wl_region_add(region, r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad);
        }
        c.wl_surface_set_input_region(self.surface, region);
        c.wl_region_destroy(region);
        c.wl_surface_commit(self.surface);
    }

    fn setInteractiveInputRegion(self: *SelectionOverlay) void {
        const region = c.wl_compositor_create_region(self.conn.compositor);
        c.wl_region_add(region, 0, 0, self.width, self.height);
        c.wl_surface_set_input_region(self.surface, region);
        c.wl_region_destroy(region);
        c.wl_surface_commit(self.surface);
    }

    // ---- Scroll capture: incremental in-memory stitching ----
    fn disposeAccumulated(self: *SelectionOverlay) void {
        if (self.accumulated) |*img| {
            img.deinit(self.allocator);
            self.accumulated = null;
        }
        if (self.stitch_results) |*res| {
            res.deinit(self.allocator);
            self.stitch_results = null;
        }
        self.last_result = null;
        self.last_confident = false;
        self.frame_count = 0;
        self.first_capture_done = false;
    }

    /// Capture the first frame right when the user clicks Scroll, so the
    /// user does not need to scroll back to the start position first.
    /// Called from the main loop: the border has just been repainted by
    /// render() and its commit is already in the compositor's queue, so the
    /// frame grabbed here shows clean content — the orange border is
    /// cropped out by captureRegionContent().
    fn firstCapture(self: *SelectionOverlay) void {
        const rect = self.getSelection() orelse return;
        var img = capture_mod.captureRegionContent(self.allocator, self.conn, rect) catch |err| {
            std.debug.print("First-frame capture failed: {}\n", .{err});
            return;
        };
        const results = std.ArrayList(types.OverlapResult).initCapacity(self.allocator, 16) catch {
            img.deinit(self.allocator);
            return;
        };
        self.accumulated = img;
        self.stitch_results = results;
        self.frame_count = 1;
        self.first_capture_done = true;
        self.dirty = true;
        std.debug.print("Scroll capture started: frame 1 = {d}x{d}, click 'Add' after each page scroll\n", .{ img.width, img.height });
    }

    /// Capture the current selection content and stitch it onto the
    /// accumulated buffer immediately (O(frame) cost, no batch pass at the
    /// end).
    fn captureAndStitch(self: *SelectionOverlay) void {
        if (!self.first_capture_done) {
            self.firstCapture();
            return;
        }
        const rect = self.getSelection() orelse return;
        var new_img = capture_mod.captureRegionContent(self.allocator, self.conn, rect) catch |err| {
            std.debug.print("Frame capture failed: {}\n", .{err});
            return;
        };
        defer new_img.deinit(self.allocator);

        var acc = self.accumulated orelse return;
        const stitched = stitch.stitchTwoImages(self.allocator, acc, new_img, .{}) catch |err| {
            std.debug.print("Stitch failed: {}\n", .{err});
            return;
        };

        // stitchTwoImages copies pixels, so the old accumulated buffer and
        // the frame we just consumed are both free to release.
        acc.deinit(self.allocator);
        self.accumulated = stitched.image;
        self.last_result = stitched.result;
        self.last_confident = stitched.result.confident;
        if (self.stitch_results) |*res| {
            res.append(self.allocator, stitched.result) catch {};
        }
        self.frame_count += 1;
        self.dirty = true;

        std.debug.print(
            "Frame {d}: overlap={d}px score={d:.2} confident={} total={d}px\n",
            .{ self.frame_count, stitched.result.overlap, stitched.result.score, stitched.result.confident, self.accumulated.?.height },
        );
    }
};

// ---- Callbacks ----
fn layerConfigure(data: ?*anyopaque, ls: ?*c.struct_zwlr_layer_surface_v1, serial: u32, w: u32, h: u32) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    self.width = @intCast(w); self.height = @intCast(h); self.configured = true;
    c.zwlr_layer_surface_v1_ack_configure(ls, serial);
}
fn layerClosed(data: ?*anyopaque, _: ?*c.struct_zwlr_layer_surface_v1) callconv(.c) void { @as(*SelectionOverlay, @ptrCast(@alignCast(data))).should_close = true; }
const layerListener = c.zwlr_layer_surface_v1_listener{ .configure = layerConfigure, .closed = layerClosed };

fn pointerEnter(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    self.pointer_x = @as(f64, @floatFromInt(sx)) / 256.0;
    self.pointer_y = @as(f64, @floatFromInt(sy)) / 256.0;
}
fn pointerLeave(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface) callconv(.c) void {}
fn pointerMotion(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    self.pointer_x = @as(f64, @floatFromInt(sx)) / 256.0;
    self.pointer_y = @as(f64, @floatFromInt(sy)) / 256.0;
    if (self.state == .Selecting) { self.sel_end_x = self.pointer_x; self.sel_end_y = self.pointer_y; self.dirty = true; }
}
fn pointerButton(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32, button: u32, state: u32) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (button != 272) return;
    self.dirty = true;
    switch (self.state) {
        .Idle => {
            if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
                self.state = .Selecting;
                self.sel_start_x = self.pointer_x;
                self.sel_start_y = self.pointer_y;
                self.sel_end_x = self.pointer_x;
                self.sel_end_y = self.pointer_y;
            }
        },
        .Selecting => {
            if (state == c.WL_POINTER_BUTTON_STATE_RELEASED) self.state = .Annotating;
        },
        .Annotating => {
            if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
                switch (self.hitTestToolbar(self.pointer_x, self.pointer_y)) {
                    .ScrollSS => {
                        self.state = .ScrollingCapture;
                        // Repaint the orange border + strip (commits in
                        // render()), then let the main loop grab the current
                        // view as frame 1 — deferred so our repaint is what
                        // the compositor shows when it takes the screenshot.
                        self.pending_capture = true;
                        self.setStripInputRegion();
                    },
                    .Cancel => { self.pending_action = .Cancel; self.state = .Done; },
                    .Save, .Copy => { self.pending_action = self.hitTestToolbar(self.pointer_x, self.pointer_y); self.state = .Done; },
                    .None => { self.state = .Selecting; self.sel_start_x = self.pointer_x; self.sel_start_y = self.pointer_y; self.sel_end_x = self.pointer_x; self.sel_end_y = self.pointer_y; },
                }
            }
        },
        .ScrollingCapture => {
            if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
                switch (self.hitTestStrip(self.pointer_x, self.pointer_y)) {
                    .ScrollSS => self.pending_capture = true,
                    .Save => {
                        self.pending_action = .ScrollSS;
                        self.state = .Done;
                        self.setInteractiveInputRegion();
                    },
                    .Cancel => {
                        self.disposeAccumulated();
                        self.state = .Annotating;
                        self.setInteractiveInputRegion();
                    },
                    else => {},
                }
            }
        },
        .Done => {},
    }
}

fn pointerAxis(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32, _: c.wl_fixed_t) callconv(.c) void {}
fn pointerFrame(_: ?*anyopaque, _: ?*c.wl_pointer) callconv(.c) void {}
fn pointerAxisSource(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32) callconv(.c) void {}
fn pointerAxisStop(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32) callconv(.c) void {}
fn pointerAxisDiscrete(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: i32) callconv(.c) void {}
fn pointerAxisValue120(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: i32) callconv(.c) void {}
fn pointerAxisRelativeDirection(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32) callconv(.c) void {}
const pointerListener = c.wl_pointer_listener{ .enter = pointerEnter, .leave = pointerLeave, .motion = pointerMotion, .button = pointerButton, .axis = pointerAxis, .frame = pointerFrame, .axis_source = pointerAxisSource, .axis_stop = pointerAxisStop, .axis_discrete = pointerAxisDiscrete, .axis_value120 = pointerAxisValue120, .axis_relative_direction = pointerAxisRelativeDirection };

fn keyboardKeymap(_: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: i32, _: u32) callconv(.c) void {}
fn keyboardEnter(_: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: ?*c.wl_surface, _: ?*c.wl_array) callconv(.c) void {}
fn keyboardLeave(_: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: ?*c.wl_surface) callconv(.c) void {}
fn keyboardKey(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (state != c.WL_KEYBOARD_KEY_STATE_PRESSED) return;
    self.dirty = true;
    switch (self.state) {
        .ScrollingCapture => {
            if (key == 1) { // ESC: back to annotating
                self.disposeAccumulated();
                self.pending_capture = false;
                self.state = .Annotating;
                self.setInteractiveInputRegion();
            } else if (key == 28) { // ENTER: save result
                self.pending_action = .ScrollSS;
                self.state = .Done;
                self.setInteractiveInputRegion();
            } else if (key == 30) { // 'a': add next frame (same as clicking Add)
                self.pending_capture = true;
            }
        },
        .Annotating => { if (key == 1) self.state = .Idle else if (key == 28) { self.pending_action = .Save; self.state = .Done; } },
        .Idle, .Selecting => { if (key == 1) { self.pending_action = .Cancel; self.state = .Done; } },
        .Done => {},
    }
}
fn keyboardModifiers(_: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
fn keyboardRepeatInfo(_: ?*anyopaque, _: ?*c.wl_keyboard, _: i32, _: i32) callconv(.c) void {}
const keyboardListener = c.wl_keyboard_listener{ .keymap = keyboardKeymap, .enter = keyboardEnter, .leave = keyboardLeave, .key = keyboardKey, .modifiers = keyboardModifiers, .repeat_info = keyboardRepeatInfo };
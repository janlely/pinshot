const std = @import("std");
const c = @import("c");
const types = @import("types.zig");
const wayland_mod = @import("wayland.zig");
const backend = @import("backend.zig");
const shell_mod = @import("shell.zig");
const stitch = @import("stitch.zig");
const annotate = @import("annotate.zig");
const svg = @import("svg.zig");
const icons = @import("icons");
const png = @import("png.zig");
const util = @import("util.zig");

const WaylandConnection = wayland_mod.WaylandConnection;
const Shell = shell_mod.Shell;

const State = enum { Idle, Selecting, Annotating, ScrollingCapture, Done };
const Action = enum { None, Save, Copy, ScrollSS, ScrollCopy, Cancel };
const BtnRect = struct { x: f64, y: f64, w: f64, h: f64 };

const INK = svg.Rgb{ .r = 0.0, .g = 0.0, .b = 0.0 };
const ACCENT = svg.Rgb{ .r = 0.2, .g = 0.6, .b = 1.0 };
const DISABLED = svg.Rgb{ .r = 0.72, .g = 0.72, .b = 0.72 };

/// Identity of a toolbar button. Icons are drawn per kind; no text labels.
const BtnKind = enum {
    tool_pencil,
    tool_rect,
    tool_ellipse,
    tool_line,
    tool_arrow,
    tool_mosaic,
    tool_text,
    undo,
    exit,
    save,
    copy,
    scroll,
    strip_save,
    strip_copy,
    strip_cancel,
};

const ANNOTATE_KINDS = [_]BtnKind{
    .tool_pencil, .tool_rect,   .tool_ellipse, .tool_line,
    .tool_arrow,  .tool_mosaic, .tool_text,    .undo,
    .exit,        .save,        .copy,         .scroll,
};
const STRIP_KINDS = [_]BtnKind{ .strip_save, .strip_copy, .strip_cancel };

const SubHit = union(enum) { size, alpha, color: usize, mode: usize };
const Slider = enum { size, alpha };

const SubLayout = struct {
    size_track: BtnRect,
    alpha_track: BtnRect,
    swatches: [6]BtnRect,
    mode_btns: [3]BtnRect,
    area: BtnRect,
};

const MOSAIC_MODE_LABELS = [_][]const u8{ "Block", "Blur", "Solid" };

fn mosaicModeAt(i: usize) annotate.MosaicMode {
    return switch (i) {
        0 => .block_mean,
        1 => .blur,
        else => .solid,
    };
}

/// Opt-in diagnostic logging for the IME (zwp_text_input_v3) event flow.
fn imeLog() bool {
    const e = std.c.getenv("PINSHOT_DEBUG_IME") orelse return false;
    return std.mem.span(e).len != 0;
}

const SWATCH_COLORS = [_]annotate.Color{
    .{ .r = 231, .g = 76, .b = 60 }, // red
    .{ .r = 243, .g = 156, .b = 18 }, // orange
    .{ .r = 241, .g = 196, .b = 15 }, // yellow
    .{ .r = 46, .g = 204, .b = 113 }, // green
    .{ .r = 52, .g = 152, .b = 219 }, // blue
    .{ .r = 30, .g = 30, .b = 30 }, // black
};

const BTN_W: f64 = 36;
const BTN_H: f64 = 36;
const BTN_GAP: f64 = 5;
const PAD: f64 = 8;
const SUB_H: f64 = 36;
const SUB_GAP: f64 = 6; // vertical gap between the toolbar and its sub-toolbar
const TOOLBAR_GAP: f64 = 8; // vertical gap between the selection and the toolbar
const ICON: f64 = 24; // rendered icon content size, centered in the button
const SIG_STEP: u32 = 8; // horizontal decimation for the scroll-change signature
const MIN_SHIFT_RATIO: f64 = 0.40; // stitch once scrolled >= 40% of the frame height
const SCROLL_ALIGNED_MAD: f64 = 60.0; // fg-weighted MAD below which the view is still "aligned"
const MAX_SCROLL_PX: u32 = 20000; // safety cap for auto-capture output height
const PREVIEW_W: f64 = 120; // fixed width of the scroll-capture thumbnail preview
const PREVIEW_GAP: f64 = 16; // gap between the selection and the preview

fn clamp(v: f64, lo: f64, hi: f64) f64 {
    return @max(lo, @min(hi, v));
}

fn fcolor(v: u8) f64 {
    return @as(f64, @floatFromInt(v)) / 255.0;
}

fn toolKindOf(kind: BtnKind) ?annotate.Kind {
    return switch (kind) {
        .tool_pencil => .pencil,
        .tool_rect => .rect,
        .tool_ellipse => .ellipse,
        .tool_line => .line,
        .tool_arrow => .arrow,
        .tool_mosaic => .mosaic,
        .tool_text => .text,
        else => null,
    };
}

fn toolBtnKind(k: annotate.Kind) BtnKind {
    return switch (k) {
        .pencil => .tool_pencil,
        .rect => .tool_rect,
        .ellipse => .tool_ellipse,
        .line => .tool_line,
        .arrow => .tool_arrow,
        .mosaic => .tool_mosaic,
        .text => .tool_text,
    };
}

fn colorEq(a: annotate.Color, b: annotate.Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b;
}

fn mapKeyToChar(key: u32) ?u8 {
    return switch (key) {
        2 => '1',
        3 => '2',
        4 => '3',
        5 => '4',
        6 => '5',
        7 => '6',
        8 => '7',
        9 => '8',
        10 => '9',
        11 => '0',
        16 => 'q',
        17 => 'w',
        18 => 'e',
        19 => 'r',
        20 => 't',
        21 => 'y',
        22 => 'u',
        23 => 'i',
        24 => 'o',
        25 => 'p',
        30 => 'a',
        31 => 's',
        32 => 'd',
        33 => 'f',
        34 => 'g',
        35 => 'h',
        36 => 'j',
        37 => 'k',
        38 => 'l',
        44 => 'z',
        45 => 'x',
        46 => 'c',
        47 => 'v',
        48 => 'b',
        49 => 'n',
        50 => 'm',
        57 => ' ',
        12 => '-',
        13 => '=',
        52 => '.',
        53 => '/',
        39 => ';',
        40 => '\'',
        51 => ',',
        26 => '[',
        27 => ']',
        43 => '\\',
        else => null,
    };
}

fn fgray(r: u32, g: u32, b: u32) u8 {
    return @intCast(@min(255, (r * 299 + g * 587 + b * 114 + 500) / 1000));
}

/// Grayscale signature for the vertical-scroll gate: horizontally decimated
/// only, keeping full vertical resolution. Decimating Y by SIG_STEP caused the
/// gate to misfire whenever the scroll was not a multiple of SIG_STEP (e.g.
/// 92px landed at 88 or 96, a 4px residual that read as "not aligned").
fn frameSignature(allocator: std.mem.Allocator, img: types.ImageBuffer, xstep: u32) ![]u8 {
    const w = img.width / xstep;
    const h = img.height;
    if (w == 0 or h == 0) return error.InvalidImage;
    const sig = try allocator.alloc(u8, w * h);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const row = img.row(y);
        const base = y * w;
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const i = x * xstep * 4;
            if (i + 2 >= row.len) break;
            sig[base + x] = fgray(row[i], row[i + 1], row[i + 2]);
        }
    }
    return sig;
}

/// Decide whether the view has scrolled by at least `min_shift_rows` vertical
/// pixels since `prev` was captured.
///
/// Robust on sparse/light pages (where a full-range argmin can lock onto a
/// wrong large offset): we only try small shifts (<= min_shift_rows) and check
/// whether any of them still aligns the two frames. If none does, the content
/// has moved past min_shift_rows. The alignment score is foreground-weighted
/// by pixel darkness so the near-white background is ignored.
fn scrolledPastMin(prev: []const u8, cur: []const u8, w: u32, h: u32, min_shift_rows: u32) bool {
    const max_d = @min(min_shift_rows, h -| 1);
    var best: f64 = std.math.floatMax(f64);
    var d: u32 = 0;
    while (d <= max_d) : (d += 1) {
        const rows = h - d;
        if (rows == 0) break;
        var wsum: u64 = 0;
        var wtot: u64 = 0;
        var r: u32 = 0;
        while (r < rows) : (r += 1) {
            const cy = r * w;
            const py = (d + r) * w;
            var c_: u32 = 0;
            while (c_ < w) : (c_ += 1) {
                const av: u32 = prev[py + c_];
                const bv: u32 = cur[cy + c_];
                const diff: u32 = if (av > bv) av - bv else bv - av;
                const weight: u32 = 255 - av; // darkness of the reference pixel
                wsum += diff * weight;
                wtot += weight;
            }
        }
        const mad = @as(f64, @floatFromInt(wsum)) / @as(f64, @floatFromInt(wtot + 1));
        if (mad < best) best = mad;
    }
    return best > SCROLL_ALIGNED_MAD;
}

pub const SelectionOverlay = struct {
    conn: *WaylandConnection,
    shell: Shell,
    shm_pool: ?*c.wl_shm_pool,
    buffers: [2]ShmSlot,
    current_buffer: u32,
    buf_width: i32,
    buf_height: i32,
    cairo_surface: ?*c.cairo_surface_t,
    cairo_cr: ?*c.cairo_t,
    pointer: ?*c.wl_pointer,
    keyboard: ?*c.wl_keyboard,
    state: State,
    pending_action: Action,
    sel_start_x: f64,
    sel_start_y: f64,
    sel_end_x: f64,
    sel_end_y: f64,
    pointer_x: f64,
    pointer_y: f64,
    dirty: bool,
    allocator: std.mem.Allocator,
    btn_rects: [16]BtnRect,
    btn_count: usize,
    frame_count: u32,
    accumulated: ?types.ImageBuffer,
    prev_accumulated: ?types.ImageBuffer,
    stitch_results: ?std.ArrayList(types.OverlapResult),
    last_result: ?types.OverlapResult,
    last_confident: bool,
    pending_capture: bool,
    first_capture_done: bool,
    scroll_paused: bool,
    preview_on_left: bool,
    last_sig: ?[]u8,
    frame_dump_dir: ?[]u8,
    frame_dump_count: u32,
    last_dump_ms: u64,

    // ---- Annotation state ----
    annotations: std.ArrayList(annotate.Annotation),
    draft: ?annotate.Draft,
    base_img: ?types.ImageBuffer,
    // Full-screen opaque backdrop for backends that can't composite a
    // transparent fullscreen overlay (GNOME). Its pixels are the "screen" the
    // overlay shows and crops from.
    background: ?types.ImageBuffer,
    base_x: i32,
    base_y: i32,
    active_tool: ?annotate.Kind,
    tool_color: annotate.Color,
    tool_width: f64,
    tool_alpha: f64,
    mosaic_mode: annotate.MosaicMode,
    editing_text: bool,
    text_anchor: types.Point,
    text_buf: std.ArrayList(u8),
    text_input: ?*c.struct_zwp_text_input_v3,
    ime_focused: bool,
    ime_active: bool,
    preedit: std.ArrayList(u8),
    sub_layout: SubLayout,
    dragging_slider: ?Slider,
    toolbar_ox: f64,
    toolbar_oy: f64,
    toolbar_bg: BtnRect,
    dragging_toolbar: bool,
    drag_grab_dx: f64,
    drag_grab_dy: f64,
    scroll_locked: bool,
    scroll_hidden: bool,
    cursor_visible: bool,
    cursor_theme: ?*c.struct_wl_cursor_theme,
    cursor_surface: ?*c.wl_surface,
    pointer_serial: u32,
    pointer_on_control: bool,

    // Scroll control bar (GNOME-only): a small focused toplevel shown while
    // the full-screen overlay is hidden during scroll capture.
    control: Shell,
    control_buffer: ?*c.wl_buffer,
    control_shm_pool: ?*c.wl_shm_pool,
    control_data: []u8,
    control_size: usize,
    control_active: bool,

    const ShmSlot = struct { buffer: ?*c.wl_buffer, data: []u8, size: usize };

    pub fn init(conn: *WaylandConnection, allocator: std.mem.Allocator) SelectionOverlay {
        return .{
            .conn = conn,
            .shell = .{},
            .shm_pool = null,
            .buffers = [_]ShmSlot{ .{ .buffer = null, .data = &.{}, .size = 0 }, .{ .buffer = null, .data = &.{}, .size = 0 } },
            .current_buffer = 0,
            .buf_width = 0,
            .buf_height = 0,
            .cairo_surface = null,
            .cairo_cr = null,
            .pointer = null,
            .keyboard = null,
            .state = .Idle,
            .pending_action = .None,
            .sel_start_x = 0,
            .sel_start_y = 0,
            .sel_end_x = 0,
            .sel_end_y = 0,
            .pointer_x = 0,
            .pointer_y = 0,
            .btn_rects = std.mem.zeroes([16]BtnRect),
            .btn_count = 0,
            .frame_count = 0,
            .accumulated = null,
            .prev_accumulated = null,
            .stitch_results = null,
            .last_result = null,
            .last_confident = false,
            .pending_capture = false,
            .first_capture_done = false,
            .scroll_paused = false,
            .preview_on_left = true,
            .last_sig = null,
            .frame_dump_dir = null,
            .frame_dump_count = 0,
            .last_dump_ms = 0,
            .annotations = std.ArrayList(annotate.Annotation).empty,
            .draft = null,
            .base_img = null,
            .background = null,
            .base_x = 0,
            .base_y = 0,
            .active_tool = null,
            .tool_color = .{ .r = 231, .g = 76, .b = 60 },
            .tool_width = 4.0,
            .tool_alpha = 1.0,
            .mosaic_mode = .block_mean,
            .editing_text = false,
            .text_anchor = .{ .x = 0, .y = 0 },
            .text_buf = std.ArrayList(u8).empty,
            .text_input = null,
            .ime_focused = false,
            .ime_active = false,
            .preedit = std.ArrayList(u8).empty,
            .sub_layout = std.mem.zeroes(SubLayout),
            .dragging_slider = null,
            .toolbar_ox = 0,
            .toolbar_oy = 0,
            .toolbar_bg = std.mem.zeroes(BtnRect),
            .dragging_toolbar = false,
            .drag_grab_dx = 0,
            .drag_grab_dy = 0,
            .scroll_locked = false,
            .scroll_hidden = false,
            .cursor_visible = true,
            .cursor_theme = null,
            .cursor_surface = null,
            .pointer_serial = 0,
            .pointer_on_control = false,
            .control = .{},
            .control_buffer = null,
            .control_shm_pool = null,
            .control_data = &.{},
            .control_size = 0,
            .control_active = false,
            .dirty = true,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SelectionOverlay) void {
        backend.stopStream();
        self.disposeAccumulated();
        self.freeBase();
        if (self.background) |*bg| {
            bg.deinit(self.allocator);
            self.background = null;
        }
        self.discardDraft();
        self.text_buf.deinit(self.allocator);
        self.preedit.deinit(self.allocator);
        if (self.text_input) |ti| c.zwp_text_input_v3_destroy(ti);
        if (self.frame_dump_dir) |d| self.allocator.free(d);
        for (self.annotations.items) |*ann| ann.deinit(self.allocator);
        self.annotations.deinit(self.allocator);
        if (self.cairo_cr) |cr| c.cairo_destroy(cr);
        if (self.cairo_surface) |cs| c.cairo_surface_destroy(cs);
        self.freeBuffers();
        if (self.pointer) |p| c.wl_pointer_destroy(p);
        if (self.keyboard) |k| c.wl_keyboard_destroy(k);
        if (self.cursor_surface) |s| c.wl_surface_destroy(s);
        if (self.cursor_theme) |t| c.wl_cursor_theme_destroy(t);
        self.freeControl();
        self.shell.destroy();
    }

    pub fn run(self: *SelectionOverlay) !?types.Rect {
        try self.createShell();
        try self.setupPointer();
        try self.setupKeyboard();
        try self.conn.roundtrip();
        self.setupTextInput();
        try self.ensureBuffers();
        self.setupCursorTheme();
        self.setupFrameDump();
        while (!self.shell.closed and self.state != .Done) {
            if (self.shell.width != self.buf_width or self.shell.height != self.buf_height) {
                try self.ensureBuffers();
            }
            if (self.dirty) {
                if (self.state == .ScrollingCapture and self.control_active) {
                    self.renderControl();
                } else if (!(self.state == .ScrollingCapture and self.scroll_hidden)) {
                    self.render();
                }
                self.dirty = false;
            }
            if (self.pending_capture and self.state == .ScrollingCapture) {
                self.pending_capture = false;
                self.captureAndStitch();
            }
            // Wake periodically while typing (cursor blink) or in scroll mode
            // (auto-capture polling).
            const timeout: i32 = if (self.editing_text) 200 else if (self.state == .ScrollingCapture) 150 else -1;
            try self.dispatchTimed(timeout);
            if (self.editing_text) self.updateBlink();
            if (self.state == .ScrollingCapture) self.maybeAutoCapture();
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

    pub fn getAction(self: *SelectionOverlay) Action {
        return self.pending_action;
    }
    pub fn getResultImage(self: *SelectionOverlay) ?types.ImageBuffer {
        return self.accumulated;
    }
    pub fn getStitchResults(self: *SelectionOverlay) []types.OverlapResult {
        return if (self.stitch_results) |r| r.items else &[_]types.OverlapResult{};
    }
    pub fn getAnnotations(self: *SelectionOverlay) []const annotate.Annotation {
        return self.annotations.items;
    }

    /// Set the opaque full-screen backdrop (owns the ImageBuffer). Used by
    /// backends that cannot composite a transparent fullscreen overlay.
    pub fn setBackground(self: *SelectionOverlay, bg: ?types.ImageBuffer) void {
        self.background = bg;
    }

    pub fn getBackground(self: *SelectionOverlay) ?types.ImageBuffer {
        return self.background;
    }

    // ---- Setup ----
    fn createShell(self: *SelectionOverlay) !void {
        try backend.createShell(self.conn, &self.shell);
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

    fn setupTextInput(self: *SelectionOverlay) void {
        const mgr = self.conn.text_input_manager orelse return;
        const seat = self.conn.seat orelse return;
        const ti = c.zwp_text_input_manager_v3_get_text_input(mgr, seat);
        if (ti == null) return;
        self.text_input = ti;
        _ = c.zwp_text_input_v3_add_listener(ti, &textInputListener, self);
    }

    fn enableIme(self: *SelectionOverlay) void {
        const ti = self.text_input orelse return;
        if (!self.ime_focused) return;
        // enable() resets content_type/cursor_rectangle/surrounding_text, so all
        // state requests MUST follow enable and be applied by the next commit.
        c.zwp_text_input_v3_enable(ti);
        c.zwp_text_input_v3_set_content_type(ti, 0, 0); // hint none, purpose normal
        const font_h: i32 = @intFromFloat(@max(12.0, self.tool_width * 2.0));
        c.zwp_text_input_v3_set_cursor_rectangle(ti, self.text_anchor.x, self.text_anchor.y - font_h, 1, font_h);
        self.sendSurrounding();
        self.ime_active = true;
        self.dirty = true;
    }

    /// Tell the compositor/IME the committed text around the cursor (UTF-8, no
    /// selection, cursor at the end). This lets the input method issue
    /// delete_surrounding_text for Backspace, and re-sync after edits.
    fn sendSurrounding(self: *SelectionOverlay) void {
        const ti = self.text_input orelse return;
        const buf = self.allocator.allocSentinel(u8, self.text_buf.items.len, 0) catch return;
        defer self.allocator.free(buf);
        if (self.text_buf.items.len > 0) {
            @memcpy(buf[0..self.text_buf.items.len], self.text_buf.items);
        }
        const n: i32 = @intCast(self.text_buf.items.len);
        c.zwp_text_input_v3_set_surrounding_text(ti, @ptrCast(buf.ptr), n, n);
        c.zwp_text_input_v3_commit(ti);
    }

    fn disableIme(self: *SelectionOverlay) void {
        self.preedit.clearRetainingCapacity();
        if (self.ime_active) {
            self.ime_active = false;
            if (self.text_input) |ti| {
                c.zwp_text_input_v3_disable(ti);
                c.zwp_text_input_v3_commit(ti);
            }
            self.dirty = true;
        }
    }

    fn popUtf8Back(self: *SelectionOverlay, before_bytes: u32) void {
        var n: usize = @min(@as(usize, before_bytes), self.text_buf.items.len);
        while (n > 0) : (n -= 1) {
            _ = self.text_buf.pop();
        }
        // Trim any trailing UTF-8 continuation bytes so we don't split a char.
        while (self.text_buf.items.len > 0 and (self.text_buf.items[self.text_buf.items.len - 1] & 0xC0) == 0x80) {
            _ = self.text_buf.pop();
        }
    }

    /// Remove exactly one trailing UTF-8 character (used for raw Backspace in
    /// passthrough/English mode where fcitx forwards the key to us).
    fn deleteLastChar(self: *SelectionOverlay) void {
        const items = self.text_buf.items;
        if (items.len == 0) return;
        var end: usize = items.len - 1;
        while (end > 0 and (items[end] & 0xC0) == 0x80) end -= 1; // skip continuations
        while (self.text_buf.items.len > end) _ = self.text_buf.pop();
    }

    fn setupCursorTheme(self: *SelectionOverlay) void {
        if (self.conn.shm == null or self.conn.compositor == null) return;
        self.cursor_theme = c.wl_cursor_theme_load(null, 24, self.conn.shm);
        self.cursor_surface = c.wl_compositor_create_surface(self.conn.compositor);
    }

    fn dispatchTimed(self: *SelectionOverlay, timeout_ms: i32) !void {
        while (c.wl_display_prepare_read(self.conn.display) != 0) {
            if (c.wl_display_dispatch_pending(self.conn.display) < 0) return error.WaylandConnectionFailed;
        }
        _ = c.wl_display_flush(self.conn.display);
        var pfd = std.mem.zeroes(c.struct_pollfd);
        pfd.fd = c.wl_display_get_fd(self.conn.display);
        pfd.events = 0x0001; // POLLIN
        if (c.poll(&pfd, 1, timeout_ms) < 0) return error.WaylandConnectionFailed;
        _ = c.wl_display_read_events(self.conn.display);
        if (c.wl_display_dispatch_pending(self.conn.display) < 0) return error.WaylandConnectionFailed;
    }

    fn updateBlink(self: *SelectionOverlay) void {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        const ms: u64 = @as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000_000;
        const visible = ((ms / 500) & 1) == 0;
        if (visible != self.cursor_visible) {
            self.cursor_visible = visible;
            self.dirty = true;
        }
    }

    fn applyCursor(self: *SelectionOverlay) void {
        if (self.pointer == null or self.pointer_serial == 0) return;
        if (self.cursor_theme == null or self.cursor_surface == null) return;
        // Crosshair while selecting (idle/dragging) or drawing a marker;
        // otherwise show the plain default arrow (the "original" pointer).
        const crosshair = self.state == .Idle or self.state == .Selecting or (self.state == .Annotating and self.active_tool != null);
        var cursor: [*c]c.struct_wl_cursor = null;
        if (crosshair) {
            cursor = c.wl_cursor_theme_get_cursor(self.cursor_theme, "crosshair");
        } else {
            cursor = c.wl_cursor_theme_get_cursor(self.cursor_theme, "left_ptr");
            if (cursor == null) cursor = c.wl_cursor_theme_get_cursor(self.cursor_theme, "default");
            if (cursor == null) cursor = c.wl_cursor_theme_get_cursor(self.cursor_theme, "arrow");
        }
        if (cursor == null) return;
        const image = cursor.*.images[0];
        if (image == null) return;
        const buffer = c.wl_cursor_image_get_buffer(image);
        if (buffer == null) return;
        c.wl_pointer_set_cursor(self.pointer, self.pointer_serial, self.cursor_surface, @intCast(image.*.hotspot_x), @intCast(image.*.hotspot_y));
        c.wl_surface_attach(self.cursor_surface, buffer, 0, 0);
        c.wl_surface_damage_buffer(self.cursor_surface, 0, 0, @intCast(image.*.width), @intCast(image.*.height));
        c.wl_surface_commit(self.cursor_surface);
    }

    // ---- SHM ----
    fn freeBuffers(self: *SelectionOverlay) void {
        for (&self.buffers) |*slot| {
            if (slot.buffer) |b| c.wl_buffer_destroy(b);
            slot.buffer = null;
        }
        if (self.buffers[0].data.len > 0) {
            _ = c.munmap(self.buffers[0].data.ptr, self.buffers[0].size * 2);
        }
        self.buffers = [_]ShmSlot{ .{ .buffer = null, .data = &.{}, .size = 0 }, .{ .buffer = null, .data = &.{}, .size = 0 } };
        if (self.shm_pool) |p| c.wl_shm_pool_destroy(p);
        self.shm_pool = null;
        self.buf_width = 0;
        self.buf_height = 0;
    }

    fn allocBuffers(self: *SelectionOverlay) !void {
        if (self.shell.width <= 0 or self.shell.height <= 0) return;
        const stride = self.shell.width * 4;
        const buf_size: usize = @intCast(stride * self.shell.height);
        const pool_size = buf_size * 2;
        const fd = c.memfd_create("pinshot-buf", c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
        if (fd < 0) return error.OutOfMemory;
        if (c.ftruncate(fd, @intCast(pool_size)) < 0) {
            _ = c.close(fd);
            return error.OutOfMemory;
        }
        self.shm_pool = c.wl_shm_create_pool(self.conn.shm, fd, @intCast(pool_size));
        const data = c.mmap(null, pool_size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        if (data == c.MAP_FAILED) {
            _ = c.close(fd);
            return error.OutOfMemory;
        }
        const full: [*]u8 = @ptrCast(data);
        for (0..2) |i| {
            const offset: usize = i * buf_size;
            self.buffers[i].buffer = c.wl_shm_pool_create_buffer(self.shm_pool, @intCast(offset), self.shell.width, self.shell.height, stride, c.WL_SHM_FORMAT_ARGB8888);
            self.buffers[i].data = full[offset..][0..buf_size];
            self.buffers[i].size = buf_size;
        }
        _ = c.close(fd);
        self.buf_width = self.shell.width;
        self.buf_height = self.shell.height;
    }

    fn ensureBuffers(self: *SelectionOverlay) !void {
        if (self.buf_width == self.shell.width and self.buf_height == self.shell.height and self.buffers[0].data.len > 0) return;
        self.freeBuffers();
        try self.allocBuffers();
        self.current_buffer = 0;
        self.dirty = true;
    }

    // ---- Rendering ----
    fn render(self: *SelectionOverlay) void {
        const slot = &self.buffers[self.current_buffer];
        if (slot.data.len == 0 or self.shell.width <= 0 or self.shell.height <= 0) return;
        const stride = self.shell.width * 4;
        if (self.cairo_surface) |cs| c.cairo_surface_destroy(cs);
        if (self.cairo_cr) |cr| c.cairo_destroy(cr);
        self.cairo_surface = c.cairo_image_surface_create_for_data(slot.data.ptr, c.CAIRO_FORMAT_ARGB32, self.shell.width, self.shell.height, stride);
        self.cairo_cr = c.cairo_create(self.cairo_surface);
        const cr = self.cairo_cr;

        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        if (self.background) |bg| {
            const bgs = c.cairo_image_surface_create_for_data(bg.data.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(bg.width), @intCast(bg.height), @intCast(bg.stride));
            c.cairo_set_source_surface(cr, bgs, 0, 0);
            c.cairo_paint(cr);
            c.cairo_surface_destroy(bgs);
        } else {
            c.cairo_set_source_rgba(cr, 0, 0, 0, 0);
            c.cairo_paint(cr);
        }
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.45);
        c.cairo_paint(cr);

        if (self.state == .Selecting or self.state == .Annotating or self.state == .ScrollingCapture) {
            const sx = @min(self.sel_start_x, self.sel_end_x);
            const sy = @min(self.sel_start_y, self.sel_end_y);
            const sw = @abs(self.sel_end_x - self.sel_start_x);
            const sh = @abs(self.sel_end_y - self.sel_start_y);

            if (sw > 0 and sh > 0) {
                if (self.base_img) |base| {
                    const bs = c.cairo_image_surface_create_for_data(base.data.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(base.width), @intCast(base.height), @intCast(base.stride));
                    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
                    c.cairo_set_source_surface(cr, bs, @floatFromInt(self.base_x), @floatFromInt(self.base_y));
                    c.cairo_rectangle(cr, sx, sy, sw, sh);
                    c.cairo_fill(cr);
                    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
                    c.cairo_surface_destroy(bs);
                } else if (self.background) |bg| {
                    const bgs = c.cairo_image_surface_create_for_data(bg.data.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(bg.width), @intCast(bg.height), @intCast(bg.stride));
                    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
                    c.cairo_set_source_surface(cr, bgs, 0, 0);
                    c.cairo_rectangle(cr, sx, sy, sw, sh);
                    c.cairo_fill(cr);
                    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
                    c.cairo_surface_destroy(bgs);
                } else {
                    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
                    c.cairo_rectangle(cr, sx, sy, sw, sh);
                    c.cairo_fill(cr);
                    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
                }

                if (self.state == .ScrollingCapture) {
                    c.cairo_set_source_rgba(cr, 1.0, 0.55, 0.0, 0.95);
                    c.cairo_set_line_width(cr, 2);
                    c.cairo_rectangle(cr, sx, sy, sw, sh);
                    c.cairo_stroke(cr);
                } else {
                    c.cairo_set_source_rgba(cr, 1, 1, 1, 0.85);
                    c.cairo_set_line_width(cr, 2);
                    c.cairo_rectangle(cr, sx, sy, sw, sh);
                    c.cairo_stroke(cr);
                }
            }

            if (self.state == .Annotating) {
                self.renderAnnotations(cr, sx, sy, sw, sh);
                self.renderToolbar(cr, sx, sy, sw, sh);
            }
            if (self.state == .ScrollingCapture) {
                self.renderStrip(cr, sx, sy, sw, sh);
                self.renderPreview(cr, sx, sy, sw, sh);
            }
        }

        c.cairo_surface_flush(self.cairo_surface);
        c.cairo_destroy(cr);
        self.cairo_cr = null;
        c.cairo_surface_destroy(self.cairo_surface);
        self.cairo_surface = null;
        c.wl_surface_attach(self.shell.wl_surface, slot.buffer, 0, 0);
        c.wl_surface_damage_buffer(self.shell.wl_surface, 0, 0, self.shell.width, self.shell.height);
        c.wl_surface_commit(self.shell.wl_surface);
        self.current_buffer = 1 - self.current_buffer;
    }

    fn renderAnnotations(self: *SelectionOverlay, cr: ?*c.cairo_t, sx: f64, sy: f64, sw: f64, sh: f64) void {
        if (sw <= 0 or sh <= 0) return;
        c.cairo_save(cr);
        c.cairo_rectangle(cr, sx, sy, sw, sh);
        c.cairo_clip(cr);

        // Mosaics first so strokes/text always sit on top, matching export order.
        for (self.annotations.items) |*ann| {
            if (ann.kind == .mosaic and ann.points.len >= 2) {
                self.drawMosaicRegion(cr, ann.points[0], ann.points[1], ann.width, ann.mosaic_mode);
            }
        }
        for (self.annotations.items) |*ann| {
            if (ann.kind == .mosaic) continue;
            annotate.drawAnnotation(cr, ann.kind, ann.points, ann.color, ann.alpha, ann.width, ann.text, ann.mosaic_mode);
        }
        if (self.draft) |*d| {
            if (d.kind == .mosaic) {
                if (d.points.items.len >= 2) self.drawMosaicRegion(cr, d.points.items[0], d.points.items[1], d.width, d.mosaic_mode);
            } else {
                annotate.drawAnnotation(cr, d.kind, d.points.items, d.color, d.alpha, d.width, null, d.mosaic_mode);
            }
        }
        if (self.editing_text) {
            annotate.drawAnnotation(cr, .text, &[_]types.Point{self.text_anchor}, self.tool_color, self.tool_alpha, self.tool_width, self.text_buf.items, .block_mean);
            if (self.preedit.items.len > 0) {
                const adv = annotate.textAdvance(cr, self.tool_width, self.text_buf.items);
                const pa = types.Point{ .x = self.text_anchor.x + @as(i32, @intFromFloat(adv)), .y = self.text_anchor.y };
                annotate.drawAnnotation(cr, .text, &[_]types.Point{pa}, self.tool_color, self.tool_alpha * 0.6, self.tool_width, self.preedit.items, .block_mean);
            }
            if (self.cursor_visible) {
                annotate.drawTextCursor(cr, self.text_anchor, self.tool_width, self.text_buf.items, self.tool_color, self.tool_alpha);
            }
        }

        c.cairo_restore(cr);
    }

    /// Draw a mosaic (block-mean / blur / solid) over the live base image without
    /// mutating `base_img`, so the effect can be undone cleanly. `p0`/`p1` are in
    /// screen coordinates.
    fn drawMosaicRegion(self: *SelectionOverlay, cr: ?*c.cairo_t, p0: types.Point, p1: types.Point, width: f64, mode: annotate.MosaicMode) void {
        const x0 = @min(p0.x, p1.x);
        const y0 = @min(p0.y, p1.y);
        const x1 = @max(p0.x, p1.x);
        const y1 = @max(p0.y, p1.y);
        if (x1 <= x0 or y1 <= y0) return;

        if (mode == .solid) {
            c.cairo_set_source_rgba(cr, 0, 0, 0, 1);
            c.cairo_rectangle(cr, @floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), @floatFromInt(y1 - y0));
            _ = c.cairo_fill(cr);
            return;
        }

        const base = self.base_img orelse return;
        const bwi = @as(i32, @intCast(base.width));
        const bhi = @as(i32, @intCast(base.height));
        const cx0 = @max(x0, self.base_x);
        const cy0 = @max(y0, self.base_y);
        const cx1 = @min(x1, self.base_x + bwi);
        const cy1 = @min(y1, self.base_y + bhi);
        if (cx1 <= cx0 or cy1 <= cy0) return;

        const bx = cx0 - self.base_x;
        const by = cy0 - self.base_y;
        const bw = cx1 - cx0;
        const bh = cy1 - cy0;

        var crop = base.crop(self.allocator, @intCast(bx), @intCast(by), @intCast(bw), @intCast(bh)) catch return;
        defer crop.deinit(self.allocator);

        // The crop's top-left is (cx0, cy0) in screen space.
        annotate.applyMosaicRegion(&crop, p0, p1, cx0, cy0, width, mode, self.allocator);

        const cs = c.cairo_image_surface_create_for_data(crop.data.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(crop.width), @intCast(crop.height), @intCast(crop.stride));
        defer _ = c.cairo_surface_destroy(cs);
        c.cairo_set_source_surface(cr, cs, @floatFromInt(cx0), @floatFromInt(cy0));
        c.cairo_rectangle(cr, @floatFromInt(cx0), @floatFromInt(cy0), @floatFromInt(bw), @floatFromInt(bh));
        _ = c.cairo_fill(cr);
    }

    fn centeredToolbarX(self: *SelectionOverlay, sx: f64, sw: f64, total_w: f64) f64 {
        const max_x = @as(f64, @floatFromInt(self.shell.width)) - total_w - 2 * PAD;
        var tb_x = sx + (sw - total_w) / 2.0;
        if (tb_x < PAD) tb_x = PAD;
        if (tb_x > max_x) tb_x = max_x;
        return tb_x;
    }

    /// Best-effort vertical placement for the toolbar: below the selection
    /// (preferred), then above it, then inside near its bottom border. The manual
    /// drag offset (toolbar_ox/toolbar_oy) is applied on top.
    fn toolbarGeom(self: *SelectionOverlay) struct { bg_x: f64, bg_y: f64, tb_x: f64, tb_y: f64, w: f64, need: f64 } {
        const sx = @min(self.sel_start_x, self.sel_end_x);
        const sy = @min(self.sel_start_y, self.sel_end_y);
        const sw = @abs(self.sel_end_x - self.sel_start_x);
        const sh = @abs(self.sel_end_y - self.sel_start_y);
        const total_w = @as(f64, @floatFromInt(ANNOTATE_KINDS.len)) * BTN_W + @as(f64, @floatFromInt(ANNOTATE_KINDS.len - 1)) * BTN_GAP;
        const has_sub = self.active_tool != null;
        const need = BTN_H + 2.0 * PAD + (if (has_sub) SUB_H + 6.0 else 0.0);

        const scr_h = @as(f64, @floatFromInt(self.shell.height));
        var bg_y: f64 = undefined;
        const below_top = sy + sh + TOOLBAR_GAP;
        const above_top = sy - TOOLBAR_GAP - need;
        if (below_top + need <= scr_h - PAD) {
            bg_y = below_top;
        } else if (above_top >= PAD) {
            bg_y = above_top;
        } else {
            bg_y = sy + sh - need - PAD;
        }

        const tb_x_auto = self.centeredToolbarX(sx, sw, total_w);
        return .{
            .bg_x = tb_x_auto - PAD + self.toolbar_ox,
            .bg_y = bg_y + self.toolbar_oy,
            .tb_x = tb_x_auto + self.toolbar_ox,
            .tb_y = bg_y + PAD + self.toolbar_oy,
            .w = total_w,
            .need = need,
        };
    }

    fn renderToolbar(self: *SelectionOverlay, cr: ?*c.cairo_t, sx: f64, sy: f64, sw: f64, sh: f64) void {
        _ = sx;
        _ = sy;
        _ = sw;
        _ = sh;
        const g = self.toolbarGeom();
        const total_w = g.w;
        const tb_x = g.tb_x;
        const tb_y = g.tb_y;

        // Store the white background rect for drag hit-testing.
        self.toolbar_bg = .{ .x = g.bg_x, .y = g.bg_y, .w = total_w + 2 * PAD, .h = BTN_H + 2 * PAD };

        // White toolbar background.
        c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
        c.cairo_rectangle(cr, self.toolbar_bg.x, self.toolbar_bg.y, self.toolbar_bg.w, self.toolbar_bg.h);
        _ = c.cairo_fill(cr);

        self.btn_count = ANNOTATE_KINDS.len;
        for (ANNOTATE_KINDS, 0..) |kind, i| {
            const bx = tb_x + @as(f64, @floatFromInt(i)) * (BTN_W + BTN_GAP);
            self.btn_rects[i] = .{ .x = bx, .y = tb_y, .w = BTN_W, .h = BTN_H };

            const active = if (self.active_tool) |t| (kind == toolBtnKind(t)) else false;
            const disabled = (kind == .scroll and self.scroll_locked) or (kind == .scroll and !backend.supportsFastCapture());
            const color = if (disabled) DISABLED else if (active) ACCENT else INK;
            drawIcon(cr, kind, bx, tb_y, BTN_W, color);

            if (active) {
                // Small accent underline marks the selected tool.
                c.cairo_set_source_rgba(cr, ACCENT.r, ACCENT.g, ACCENT.b, 1);
                c.cairo_rectangle(cr, bx + 10, tb_y + BTN_H - 3, BTN_W - 20, 2);
                _ = c.cairo_fill(cr);
            }
        }

        if (self.active_tool != null) {
            // Sub-toolbar defaults below the parent with a small gap; flip above
            // when there is not enough room below.
            const sub_y = blk: {
                const below = g.bg_y + BTN_H + 2 * PAD + SUB_GAP;
                if (below + SUB_H <= @as(f64, @floatFromInt(self.shell.height)) - PAD) break :blk below;
                break :blk g.bg_y - SUB_GAP - SUB_H;
            };
            self.renderSubToolbar(cr, tb_x, sub_y, total_w);
        }
    }

    fn hitToolbarBackground(self: *SelectionOverlay, px: f64, py: f64) bool {
        const bg = self.toolbar_bg;
        if (px < bg.x or px > bg.x + bg.w or py < bg.y or py > bg.y + bg.h) return false;
        for (0..self.btn_count) |i| {
            if (inside(self.btn_rects[i], px, py)) return false;
        }
        return true;
    }

    fn computeSubLayout(tb_x: f64, sub_y: f64, mosaic: bool) SubLayout {
        const track_w = 72.0;
        const track_h = 20.0;
        const swatch = 22.0;
        const swatch_gap = 6.0;
        const track_y = sub_y + (SUB_H - track_h) / 2.0;
        const mbtn_w = 52.0;
        const mbtn_h = 22.0;
        const mbtn_gap = 6.0;
        const mbtn_y = sub_y + (SUB_H - mbtn_h) / 2.0;

        var mode_btns: [3]BtnRect = std.mem.zeroes([3]BtnRect);
        var size_track: BtnRect = std.mem.zeroes(BtnRect);
        var alpha_track: BtnRect = std.mem.zeroes(BtnRect);
        var swatches: [6]BtnRect = std.mem.zeroes([6]BtnRect);

        var cx = tb_x + 10.0;
        if (mosaic) {
            for (0..3) |i| {
                mode_btns[i] = .{ .x = cx + @as(f64, @floatFromInt(i)) * (mbtn_w + mbtn_gap), .y = mbtn_y, .w = mbtn_w, .h = mbtn_h };
            }
            cx += 3.0 * (mbtn_w + mbtn_gap) + 16.0;
        }
        size_track = .{ .x = cx, .y = track_y, .w = track_w, .h = track_h };
        cx += track_w + 20.0;
        if (!mosaic) {
            alpha_track = .{ .x = cx, .y = track_y, .w = track_w, .h = track_h };
            cx += track_w + 20.0;
        }
        if (!mosaic) {
            for (0..6) |i| {
                swatches[i] = .{ .x = cx + @as(f64, @floatFromInt(i)) * (swatch + swatch_gap), .y = sub_y + (SUB_H - swatch) / 2.0, .w = swatch, .h = swatch };
            }
        }
        const right = if (mosaic) (size_track.x + size_track.w) else (swatches[5].x + swatch);
        const area = BtnRect{ .x = tb_x, .y = sub_y, .w = (right - tb_x) + 10.0, .h = SUB_H };
        return .{ .size_track = size_track, .alpha_track = alpha_track, .swatches = swatches, .mode_btns = mode_btns, .area = area };
    }

    fn renderSubToolbar(self: *SelectionOverlay, cr: ?*c.cairo_t, tb_x: f64, sub_y: f64, _: f64) void {
        const mosaic = self.active_tool == .mosaic;
        const lay = computeSubLayout(tb_x, sub_y, mosaic);
        self.sub_layout = lay;

        // White background matching the main toolbar.
        c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
        c.cairo_rectangle(cr, lay.area.x, lay.area.y, lay.area.w, lay.area.h);
        _ = c.cairo_fill(cr);

        if (mosaic) {
            // Three blur/fill algorithm choices.
            for (MOSAIC_MODE_LABELS, 0..) |label, i| {
                renderModeButton(cr, lay.mode_btns[i], label, self.mosaic_mode == mosaicModeAt(i));
            }
        }

        // Size slider (1..28 px): block size for mean-fill, radius for blur.
        renderSlider(cr, lay.size_track, self.tool_width, 1.0, 28.0);
        if (!mosaic) {
            // Opacity slider (10%..100%).
            renderSlider(cr, lay.alpha_track, self.tool_alpha, 0.1, 1.0);
        }

        if (!mosaic) {
            for (SWATCH_COLORS, 0..) |col, i| {
                const sw = lay.swatches[i];
                const cxc = sw.x + sw.w / 2.0;
                const cyc = sw.y + sw.h / 2.0;
                const r = (sw.w - 2.0) / 2.0;
                c.cairo_set_source_rgba(cr, fcolor(col.r), fcolor(col.g), fcolor(col.b), 1);
                c.cairo_arc(cr, cxc, cyc, r, 0.0, 2.0 * std.math.pi);
                _ = c.cairo_fill(cr);
                if (colorEq(col, self.tool_color)) {
                    c.cairo_set_source_rgba(cr, 0, 0, 0, 1);
                    c.cairo_set_line_width(cr, 1.6);
                    c.cairo_arc(cr, cxc, cyc, r, 0.0, 2.0 * std.math.pi);
                    _ = c.cairo_stroke(cr);
                }
            }
        }
    }

    fn renderModeButton(cr: ?*c.cairo_t, r: BtnRect, label: []const u8, active: bool) void {
        const bg: f64 = if (active) 0.08 else 0.96;
        const ink: f64 = if (active) 1.0 else 0.0;
        c.cairo_set_source_rgba(cr, bg, bg, bg, 1);
        c.cairo_rectangle(cr, r.x, r.y, r.w, r.h);
        _ = c.cairo_fill(cr);
        c.cairo_set_source_rgba(cr, 0.2, 0.2, 0.2, 1);
        c.cairo_set_line_width(cr, 1.0);
        c.cairo_rectangle(cr, r.x + 0.5, r.y + 0.5, r.w - 1.0, r.h - 1.0);
        _ = c.cairo_stroke(cr);

        c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_NORMAL);
        c.cairo_set_font_size(cr, 12.0);
        var te: c.cairo_text_extents_t = undefined;
        _ = c.cairo_text_extents(cr, @ptrCast(label.ptr), &te);
        const tx = r.x + (r.w - te.width) / 2.0 - te.x_bearing;
        const ty = r.y + (r.h - te.height) / 2.0 - te.y_bearing;
        c.cairo_set_source_rgba(cr, ink, ink, ink, 1);
        c.cairo_move_to(cr, tx, ty);
        _ = c.cairo_show_text(cr, @ptrCast(label.ptr));
    }

    fn renderSlider(cr: ?*c.cairo_t, track: BtnRect, value: f64, vmin: f64, vmax: f64) void {
        const norm = clamp((value - vmin) / (vmax - vmin), 0.0, 1.0);
        const hx = track.x + norm * track.w;
        const cy = track.y + track.h / 2.0;
        // Track (light) + filled portion (black).
        c.cairo_set_source_rgba(cr, 0.85, 0.85, 0.85, 1);
        c.cairo_rectangle(cr, track.x, cy - 2.0, track.w, 4.0);
        _ = c.cairo_fill(cr);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 1);
        c.cairo_rectangle(cr, track.x, cy - 2.0, hx - track.x, 4.0);
        _ = c.cairo_fill(cr);
        // Handle.
        c.cairo_arc(cr, hx, cy, 6.0, 0.0, 2.0 * std.math.pi);
        _ = c.cairo_fill(cr);
    }

    fn renderStrip(self: *SelectionOverlay, cr: ?*c.cairo_t, sx: f64, sy: f64, sw: f64, sh: f64) void {
        _ = sx;
        _ = sy;
        _ = sw;
        _ = sh;
        const geo = self.stripGeom();
        const count = STRIP_KINDS.len;
        const total_w = @as(f64, @floatFromInt(count)) * BTN_W + @as(f64, @floatFromInt(count - 1)) * BTN_GAP;
        const tb_x = geo.tb_x;
        const tb_y = geo.btn_y;

        // Status line (informational, not a button).
        var status: [128]u8 = std.mem.zeroes([128]u8);
        const warn: []const u8 = if (self.last_result != null and !self.last_confident) "  low-overlap" else "";
        _ = std.fmt.bufPrint(&status, "frames {d} · {d}px{s}   Enter=save · Esc=cancel", .{
            self.frame_count,
            if (self.accumulated) |a| a.height else 0,
            warn,
        }) catch {};
        c.cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
        c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_NORMAL);
        c.cairo_set_font_size(cr, 14);
        c.cairo_move_to(cr, geo.text_x, geo.text_y);
        _ = c.cairo_show_text(cr, @ptrCast(status[0..].ptr));

        // White strip background, black buttons.
        c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
        c.cairo_rectangle(cr, tb_x - PAD, tb_y - PAD, total_w + 2 * PAD, BTN_H + 2 * PAD);
        _ = c.cairo_fill(cr);

        self.btn_count = count;
        for (STRIP_KINDS, 0..) |kind, i| {
            const bx = tb_x + @as(f64, @floatFromInt(i)) * (BTN_W + BTN_GAP);
            self.btn_rects[i] = .{ .x = bx, .y = tb_y, .w = BTN_W, .h = BTN_H };
            drawIcon(cr, kind, bx, tb_y, BTN_W, INK);
        }
    }

    /// Draw a live thumbnail of the stitched result beside the selection.
    /// Fixed width; height grows with the stitched aspect ratio. Shown only
    /// after the first stitch (frame 2 onward).
    fn renderPreview(self: *SelectionOverlay, cr: ?*c.cairo_t, sx: f64, sy: f64, sw: f64, _: f64) void {
        const acc = self.accumulated orelse return;
        if (self.frame_count < 2) return;
        if (acc.width == 0 or acc.height == 0) return;

        const tw: f64 = PREVIEW_W;
        const max_h: f64 = @as(f64, @floatFromInt(self.shell.height)) - 2 * PAD;
        var th: f64 = tw * @as(f64, @floatFromInt(acc.height)) / @as(f64, @floatFromInt(acc.width));
        th = @max(1.0, @min(th, max_h));

        // Place it to the right of the selection; fall back to the left if the
        // right side would overflow the output.
        var px: f64 = sx + sw + PREVIEW_GAP;
        if (px + tw > @as(f64, @floatFromInt(self.shell.width)) - PAD) {
            px = sx - PREVIEW_GAP - tw;
            if (px < PAD) px = PAD;
        }
        const py: f64 = sy;

        const tw_i: u32 = @intFromFloat(tw);
        const th_i: u32 = @intFromFloat(th);
        const nbytes = @as(usize, tw_i) * @as(usize, th_i) * 4;
        const thumb = self.allocator.alloc(u8, nbytes) catch return;
        defer self.allocator.free(thumb);

        const acc_w = acc.width;
        const acc_h = acc.height;
        var ty: u32 = 0;
        while (ty < th_i) : (ty += 1) {
            const src_y: usize = @as(usize, ty) * acc_h / th_i;
            const row = acc.row(@intCast(src_y));
            const dst_base = @as(usize, ty) * @as(usize, tw_i);
            var tx: u32 = 0;
            while (tx < tw_i) : (tx += 1) {
                const src_x: usize = @as(usize, tx) * acc_w / tw_i;
                const si = src_x * 4;
                const di = (dst_base + tx) * 4;
                thumb[di + 0] = row[si + 0];
                thumb[di + 1] = row[si + 1];
                thumb[di + 2] = row[si + 2];
                thumb[di + 3] = 0xFF;
            }
        }

        const surf = c.cairo_image_surface_create_for_data(thumb.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(tw_i), @intCast(th_i), @intCast(tw_i * 4));
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_set_source_surface(cr, surf, px, py);
        c.cairo_rectangle(cr, px, py, @floatFromInt(tw_i), @floatFromInt(th_i));
        _ = c.cairo_fill(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        c.cairo_surface_destroy(surf);

        c.cairo_set_source_rgba(cr, 1, 1, 1, 0.9);
        c.cairo_set_line_width(cr, 1.5);
        c.cairo_rectangle(cr, px - 1, py - 1, tw + 2, th + 2);
        _ = c.cairo_stroke(cr);
    }

    fn hitTestToolbar(self: *SelectionOverlay, px: f64, py: f64) ?BtnKind {
        if (self.state != .Annotating) return null;
        for (0..self.btn_count) |i| {
            const r = self.btn_rects[i];
            if (px >= r.x and px <= r.x + r.w and py >= r.y and py <= r.y + r.h) return ANNOTATE_KINDS[i];
        }
        return null;
    }

    fn hitTestStrip(self: *SelectionOverlay, px: f64, py: f64) ?BtnKind {
        if (self.state != .ScrollingCapture) return null;
        for (0..self.btn_count) |i| {
            const r = self.btn_rects[i];
            if (px >= r.x and px <= r.x + r.w and py >= r.y and py <= r.y + r.h) return STRIP_KINDS[i];
        }
        return null;
    }

    fn inside(r: BtnRect, px: f64, py: f64) bool {
        return px >= r.x and px <= r.x + r.w and py >= r.y and py <= r.y + r.h;
    }

    fn hitSubToolbar(self: *SelectionOverlay, px: f64, py: f64) ?SubHit {
        const lay = self.sub_layout;
        if (self.active_tool == .mosaic) {
            for (lay.mode_btns, 0..) |b, i| {
                if (inside(b, px, py)) return .{ .mode = i };
            }
        }
        if (inside(lay.size_track, px, py)) return .size;
        if (self.active_tool != .mosaic and inside(lay.alpha_track, px, py)) return .alpha;
        for (lay.swatches, 0..) |sw, i| {
            if (inside(sw, px, py)) return .{ .color = i };
        }
        return null;
    }

    /// Geometry of the scroll-capture strip (buttons below the selection).
    fn stripGeom(self: *SelectionOverlay) struct { tb_x: f64, btn_y: f64, text_x: f64, text_y: f64 } {
        const sx = @min(self.sel_start_x, self.sel_end_x);
        const sy = @min(self.sel_start_y, self.sel_end_y);
        const sw = @abs(self.sel_end_x - self.sel_start_x);
        const sh = @abs(self.sel_end_y - self.sel_start_y);
        const total_w = @as(f64, @floatFromInt(STRIP_KINDS.len)) * BTN_W + @as(f64, @floatFromInt(STRIP_KINDS.len - 1)) * BTN_GAP;
        return .{
            .tb_x = self.centeredToolbarX(sx, sw, total_w),
            .btn_y = sy + sh + TOOLBAR_GAP + PAD,
            .text_x = sx + 8,
            .text_y = @max(sy - 10, 20),
        };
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
            const pad: i32 = @intFromFloat(PAD);
            c.wl_region_add(region, r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad);
        }
        c.wl_surface_set_input_region(self.shell.wl_surface, region);
        c.wl_region_destroy(region);
        c.wl_surface_commit(self.shell.wl_surface);
    }

    fn setInteractiveInputRegion(self: *SelectionOverlay) void {
        const region = c.wl_compositor_create_region(self.conn.compositor);
        c.wl_region_add(region, 0, 0, self.shell.width, self.shell.height);
        c.wl_surface_set_input_region(self.shell.wl_surface, region);
        c.wl_region_destroy(region);
        c.wl_surface_commit(self.shell.wl_surface);
    }

    // ---- Annotation interaction helpers ----
    fn pointInSelection(self: *SelectionOverlay, px: f64, py: f64) bool {
        const sx = @min(self.sel_start_x, self.sel_end_x);
        const sy = @min(self.sel_start_y, self.sel_end_y);
        const sw = @abs(self.sel_end_x - self.sel_start_x);
        const sh = @abs(self.sel_end_y - self.sel_start_y);
        return px >= sx and px <= sx + sw and py >= sy and py <= sy + sh;
    }

    fn startDraw(self: *SelectionOverlay, px: f64, py: f64) void {
        const tool = self.active_tool orelse return;
        if (tool == .text) {
            if (self.editing_text) self.commitText();
            self.text_anchor = .{ .x = @intFromFloat(px), .y = @intFromFloat(py) };
            self.editing_text = true;
            self.text_buf.clearRetainingCapacity();
            self.enableIme();
            return;
        }
        const p = types.Point{ .x = @intFromFloat(px), .y = @intFromFloat(py) };
        self.draft = annotate.Draft.init(tool, p, self.tool_color, self.tool_alpha, self.tool_width, self.mosaic_mode, self.allocator) catch return;
    }

    fn updateDraft(self: *SelectionOverlay, sx: f64, sy: f64) void {
        if (self.draft) |*d| {
            const p = types.Point{ .x = @intFromFloat(sx), .y = @intFromFloat(sy) };
            switch (d.kind) {
                .pencil => d.points.append(self.allocator, p) catch {},
                else => {
                    if (d.points.items.len < 2) d.points.append(self.allocator, p) catch {} else d.points.items[1] = p;
                },
            }
            self.dirty = true;
        }
    }

    fn commitDraft(self: *SelectionOverlay) void {
        if (self.draft) |*d| {
            if (d.points.items.len < 2) {
                d.deinit(self.allocator);
                self.draft = null;
                return;
            }
            const pts = self.allocator.dupe(types.Point, d.points.items) catch {
                d.deinit(self.allocator);
                self.draft = null;
                return;
            };
            const ann = annotate.Annotation{ .kind = d.kind, .points = pts, .color = d.color, .alpha = d.alpha, .width = d.width, .text = null, .mosaic_mode = d.mosaic_mode };
            self.annotations.append(self.allocator, ann) catch {
                self.allocator.free(pts);
                d.deinit(self.allocator);
                self.draft = null;
                return;
            };
            d.deinit(self.allocator);
            self.draft = null;
            self.dirty = true;
        }
    }

    fn discardDraft(self: *SelectionOverlay) void {
        if (self.draft) |*d| {
            d.deinit(self.allocator);
            self.draft = null;
        }
    }

    fn undoAnnotation(self: *SelectionOverlay) void {
        // Undoing while typing discards the uncommitted text annotation.
        if (self.editing_text) {
            self.cancelTextEditing();
            self.dirty = true;
            return;
        }
        if (self.annotations.pop()) |ann| {
            var a = ann;
            a.deinit(self.allocator);
        }
        self.dirty = true;
    }

    fn cancelTextEditing(self: *SelectionOverlay) void {
        self.disableIme();
        self.editing_text = false;
        self.text_buf.clearRetainingCapacity();
    }

    fn commitText(self: *SelectionOverlay) void {
        self.disableIme();
        if (self.text_buf.items.len == 0) {
            self.editing_text = false;
            return;
        }
        const txt = self.allocator.dupe(u8, self.text_buf.items) catch {
            self.editing_text = false;
            return;
        };
        const pts = self.allocator.dupe(types.Point, &[_]types.Point{self.text_anchor}) catch {
            self.allocator.free(txt);
            self.editing_text = false;
            return;
        };
        const ann = annotate.Annotation{ .kind = .text, .points = pts, .color = self.tool_color, .alpha = self.tool_alpha, .width = self.tool_width, .text = txt };
        self.annotations.append(self.allocator, ann) catch {
            self.allocator.free(txt);
            self.allocator.free(pts);
            self.editing_text = false;
            return;
        };
        self.editing_text = false;
        self.text_buf.clearRetainingCapacity();
        self.dirty = true;
    }

    fn updateSlider(self: *SelectionOverlay, sl: Slider, px: f64) void {
        if (sl == .size) {
            const norm = clamp((px - self.sub_layout.size_track.x) / self.sub_layout.size_track.w, 0.0, 1.0);
            self.tool_width = 1.0 + norm * 27.0;
        } else {
            const norm = clamp((px - self.sub_layout.alpha_track.x) / self.sub_layout.alpha_track.w, 0.0, 1.0);
            self.tool_alpha = 0.1 + norm * 0.9;
        }
        self.dirty = true;
    }

    fn restartSelection(self: *SelectionOverlay) void {
        if (self.editing_text) self.commitText();
        self.freeBase();
        self.toolbar_ox = 0;
        self.toolbar_oy = 0;
        self.dragging_toolbar = false;
        self.state = .Selecting;
        self.sel_start_x = self.pointer_x;
        self.sel_start_y = self.pointer_y;
        self.sel_end_x = self.pointer_x;
        self.sel_end_y = self.pointer_y;
        self.applyCursor();
    }

    fn exitProgram(self: *SelectionOverlay) void {
        self.pending_action = .Cancel;
        self.state = .Done;
        self.setInteractiveInputRegion();
    }

    fn handleToolbarButton(self: *SelectionOverlay, kind: BtnKind) void {
        if (kind == .scroll and self.scroll_locked) return;
        if (kind == .scroll and !backend.supportsFastCapture()) {
            std.debug.print("pinshot: scroll capture needs a fast capture backend (not available on this compositor yet)\n", .{});
            return;
        }
        switch (kind) {
            .tool_pencil, .tool_rect, .tool_ellipse, .tool_line, .tool_arrow, .tool_mosaic, .tool_text => {
                const k = toolKindOf(kind) orelse return;
                self.cancelTextEditing();
                self.active_tool = if (self.active_tool == k) null else k;
                self.scroll_locked = true;
                self.dirty = true;
                self.applyCursor();
            },
            .undo => self.undoAnnotation(),
            .exit => {
                self.discardDraft();
                self.exitProgram();
            },
            .save => {
                self.discardDraft();
                self.pending_action = .Save;
                self.state = .Done;
            },
            .copy => {
                self.discardDraft();
                self.pending_action = .Copy;
                self.state = .Done;
            },
            .scroll => {
                self.discardDraft();
                self.cancelTextEditing();
                self.freeBase();
                self.state = .ScrollingCapture;
                self.pending_capture = true;
                // Decide which side the preview panel should sit on: opposite of
                // the selection so it doesn't cover what the user is scrolling,
                // defaulting to the left. (Wayland lets the compositor choose the
                // window's real position; this primarily drives our layout.)
                if (self.shell.width > 0) {
                    const sel_cx = (self.sel_start_x + self.sel_end_x) / 2.0;
                    self.preview_on_left = sel_cx >= @as(f64, @floatFromInt(self.shell.width)) * 0.5;
                } else {
                    self.preview_on_left = true;
                }
                // GNOME's opaque overlay cannot show the live app underneath; hide
                // the surface (no buffer) so the app is visible while scrolling
                // and the screencast captures the live desktop rather than us.
                if (backend.needsOpaqueBackground()) {
                    self.shell.hide(self.conn.display);
                    self.scroll_hidden = true;
                    self.showControlBar() catch {};
                }
                self.setStripInputRegion();
                self.applyCursor();
            },
            .strip_save, .strip_copy, .strip_cancel => {},
        }
    }

    // ---- Scroll capture: incremental in-memory stitching ----
    fn disposeAccumulated(self: *SelectionOverlay) void {
        if (self.accumulated) |*img| {
            img.deinit(self.allocator);
            self.accumulated = null;
        }
        self.disposePrevAccumulated();
        if (self.stitch_results) |*res| {
            res.deinit(self.allocator);
            self.stitch_results = null;
        }
        if (self.last_sig) |s| {
            self.allocator.free(s);
            self.last_sig = null;
        }
        self.last_result = null;
        self.last_confident = false;
        self.frame_count = 0;
        self.first_capture_done = false;
        self.scroll_paused = false;
    }

    fn disposePrevAccumulated(self: *SelectionOverlay) void {
        if (self.prev_accumulated) |*img| {
            img.deinit(self.allocator);
            self.prev_accumulated = null;
        }
    }

    fn freeBase(self: *SelectionOverlay) void {
        if (self.base_img) |*img| {
            img.deinit(self.allocator);
            self.base_img = null;
        }
    }

    /// Hide the overlay (if the backend's capture includes this surface) so a
    /// full-screen capture returns the desktop rather than our dim mask/toolbar.
    /// The next render re-attaches a real buffer.
    fn captureVisibly(self: *SelectionOverlay, rect: types.Rect) !types.ImageBuffer {
        if (backend.needsHideBeforeCapture()) {
            self.shell.hide(self.conn.display);
            defer self.dirty = true;
        }
        return backend.captureRegion(self.allocator, self.conn, rect);
    }

    fn captureContentVisibly(self: *SelectionOverlay, rect: types.Rect) !types.ImageBuffer {
        if (backend.needsHideBeforeCapture()) {
            self.shell.hide(self.conn.display);
            defer self.dirty = true;
        }
        return backend.captureRegionContent(self.allocator, self.conn, rect);
    }

    /// Capture the border-free content of a selection region via the fast frame
    /// source (used by the scroll-capture loop). Unlike `captureVisibly`, this
    /// never hides the overlay: during scroll capture the selection interior is
    /// already transparent, and the streamed frame is the live desktop.
    fn captureContentStreaming(self: *SelectionOverlay, rect: types.Rect) !types.ImageBuffer {
        return backend.captureRegionStreaming(self.allocator, self.conn, rect);
    }

    /// Hide the overlay surface for the final single-frame capture in
    /// `main.zig` (which happens after `run()` has already returned a request).
    pub fn hideOverlay(self: *SelectionOverlay) void {
        if (backend.needsHideBeforeCapture()) self.shell.hide(self.conn.display);
    }

    // ---- Scroll control bar (GNOME) ----

    fn showControlBar(self: *SelectionOverlay) !void {
        try backend.createControlShell(self.conn, &self.control, 220, 440);

        const cw = self.control.width;
        const ch = self.control.height;
        const stride = cw * 4;
        const size: usize = @intCast(stride * ch);
        const fd = c.memfd_create("pinshot-ctl", c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
        if (fd < 0) return error.OutOfMemory;
        if (c.ftruncate(fd, @intCast(size)) < 0) {
            _ = c.close(fd);
            return error.OutOfMemory;
        }
        self.control_shm_pool = c.wl_shm_create_pool(self.conn.shm, fd, @intCast(size));
        const data = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        if (data == c.MAP_FAILED) {
            _ = c.close(fd);
            return error.OutOfMemory;
        }
        self.control_buffer = c.wl_shm_pool_create_buffer(self.control_shm_pool, 0, cw, ch, stride, c.WL_SHM_FORMAT_ARGB8888);
        self.control_data = @as([*]u8, @ptrCast(data))[0..size];
        self.control_size = size;
        _ = c.close(fd);

        self.control_active = true;
        self.renderControl();
    }

    fn renderControl(self: *SelectionOverlay) void {
        if (!self.control_active or self.control_buffer == null) return;
        const cw = self.control.width;
        const ch = self.control.height;
        const cs = c.cairo_image_surface_create_for_data(self.control_data.ptr, c.CAIRO_FORMAT_ARGB32, cw, ch, cw * 4);
        const cr = c.cairo_create(cs);

        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_set_source_rgba(cr, 0.10, 0.10, 0.10, 1);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

        // Live filmstrip thumbnail of the stitched result (tall vertical preview).
        if (self.accumulated) |acc| {
            if (acc.width > 0 and acc.height > 0) {
                const max_w: f64 = 196;
                const max_h: f64 = 250;
                var tw: f64 = max_w;
                var th: f64 = tw * @as(f64, @floatFromInt(acc.height)) / @as(f64, @floatFromInt(acc.width));
                if (th > max_h) {
                    th = max_h;
                    tw = th * @as(f64, @floatFromInt(acc.width)) / @as(f64, @floatFromInt(acc.height));
                }
                const tw_i: u32 = @intFromFloat(@max(1, tw));
                const th_i: u32 = @intFromFloat(@max(1, th));
                const thumb = self.allocator.alloc(u8, @as(usize, tw_i) * @as(usize, th_i) * 4) catch null;
                if (thumb) |t| {
                    defer self.allocator.free(t);
                    const aw = acc.width;
                    const ah = acc.height;
                    var ty: u32 = 0;
                    while (ty < th_i) : (ty += 1) {
                        const sy: usize = @as(usize, ty) * ah / th_i;
                        const row = acc.row(@intCast(sy));
                        const dbase = @as(usize, ty) * @as(usize, tw_i);
                        var tx: u32 = 0;
                        while (tx < tw_i) : (tx += 1) {
                            const sx: usize = @as(usize, tx) * aw / tw_i;
                            const si = sx * 4;
                            const di = (dbase + tx) * 4;
                            t[di] = row[si];
                            t[di + 1] = row[si + 1];
                            t[di + 2] = row[si + 2];
                            t[di + 3] = 0xFF;
                        }
                    }
                    const tx0 = (220 - @as(f64, @floatFromInt(tw_i))) / 2.0;
                    const ts = c.cairo_image_surface_create_for_data(t.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(tw_i), @intCast(th_i), @intCast(tw_i * 4));
                    c.cairo_set_source_surface(cr, ts, tx0, 10);
                    c.cairo_rectangle(cr, tx0, 10, @floatFromInt(tw_i), @floatFromInt(th_i));
                    _ = c.cairo_fill(cr);
                    c.cairo_surface_destroy(ts);
                }
            }
        }

        const btns = controlButtons();
        drawControlButton(cr, btns.undo, "Undo");
        drawControlButton(cr, btns.pause, if (self.scroll_paused) "Resume" else "Pause");
        drawControlButton(cr, btns.done, "Done ✓");

        c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_NORMAL);
        c.cairo_set_font_size(cr, 13);
        const side_tag: []const u8 = if (self.preview_on_left) "L" else "R";
        var sbuf: [256]u8 = std.mem.zeroes([256]u8);
        const text = std.fmt.bufPrint(&sbuf, "[{s}] frames {d} · {d}px", .{
            side_tag,
            self.frame_count,
            if (self.accumulated) |a| a.height else 0,
        }) catch "scroll";
        c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
        c.cairo_move_to(cr, 10, 268);
        _ = c.cairo_show_text(cr, @ptrCast(text.ptr));

        var sbuf2: [256]u8 = std.mem.zeroes([256]u8);
        if (self.scroll_paused) {
            const t2 = std.fmt.bufPrint(&sbuf2, "paused", .{}) catch "paused";
            c.cairo_set_source_rgba(cr, 0.7, 0.7, 0.7, 1);
            c.cairo_move_to(cr, 10, 290);
            _ = c.cairo_show_text(cr, @ptrCast(t2.ptr));
        } else if (self.last_result) |r| {
            const t2 = std.fmt.bufPrint(&sbuf2, "overlap {d}px · score {d:.1}{s}", .{
                r.overlap,
                r.score,
                if (r.confident) "" else " · low",
            }) catch "…";
            if (r.confident) {
                c.cairo_set_source_rgba(cr, 0.4, 0.9, 0.4, 1);
            } else {
                c.cairo_set_source_rgba(cr, 1.0, 0.55, 0.2, 1);
            }
            c.cairo_move_to(cr, 10, 290);
            _ = c.cairo_show_text(cr, @ptrCast(t2.ptr));
        }

        c.cairo_surface_flush(cs);
        c.cairo_destroy(cr);
        c.cairo_surface_destroy(cs);

        c.wl_surface_attach(self.control.wl_surface, self.control_buffer, 0, 0);
        c.wl_surface_damage_buffer(self.control.wl_surface, 0, 0, cw, ch);
        c.wl_surface_commit(self.control.wl_surface);
    }

    fn freeControl(self: *SelectionOverlay) void {
        if (self.control_buffer) |b| c.wl_buffer_destroy(b);
        self.control_buffer = null;
        if (self.control_shm_pool) |p| c.wl_shm_pool_destroy(p);
        self.control_shm_pool = null;
        if (self.control_data.len > 0) _ = c.munmap(self.control_data.ptr, self.control_size);
        self.control_data = &.{};
        self.control_size = 0;
        self.control.destroy();
        self.control = .{};
        self.control_active = false;
    }

    /// Capture the chosen region once, so the annotation phase can show the real
    /// pixels and bake mosaic effects into them live (before save/copy).
    fn captureBase(self: *SelectionOverlay) void {
        self.freeBase();
        const sel = self.getSelection() orelse return;
        var img = if (self.background) |bg|
            bg.crop(self.allocator, @intCast(sel.x), @intCast(sel.y), @intCast(sel.w), @intCast(sel.h)) catch return
        else
            self.captureVisibly(sel) catch return;
        setAlphaOpaque(&img);
        self.base_img = img;
        self.base_x = sel.x;
        self.base_y = sel.y;
    }

    fn setAlphaOpaque(img: *types.ImageBuffer) void {
        const w: usize = @intCast(img.width);
        const h: usize = @intCast(img.height);
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const row = img.row(@intCast(y));
            var x: usize = 0;
            while (x < w) : (x += 1) {
                row[x * 4 + 3] = 0xFF;
            }
        }
    }

    // ---- Frame-capture debug (opt-in via PINSHOT_DEBUG_FRAMES) ----
    fn setupFrameDump(self: *SelectionOverlay) void {
        const env = std.c.getenv("PINSHOT_DEBUG_FRAMES") orelse return;
        if (std.mem.span(env).len == 0) return;

        var dir: []const u8 = ".frames";
        if (std.c.getenv("PINSHOT_FRAME_DIR")) |d| {
            const s = std.mem.span(d);
            if (s.len > 0) dir = s;
        }
        const dir_z = self.allocator.allocSentinel(u8, dir.len, 0) catch return;
        defer self.allocator.free(dir_z);
        @memcpy(dir_z[0..dir.len], dir);
        _ = c.mkdir(@ptrCast(dir_z.ptr), 0o755);

        self.frame_dump_dir = self.allocator.dupe(u8, dir) catch null;
        std.debug.print("pinshot: dumping captured frames to '{s}'\n", .{dir});

        // Truncate stats.log so a fresh run never mixes with the previous one.
        var sbuf: [512]u8 = undefined;
        const slog = std.fmt.bufPrint(&sbuf, "{s}/stats.log", .{dir}) catch return;
        sbuf[slog.len] = 0;
        const f = c.fopen(@ptrCast(slog.ptr), "w");
        if (f != null) _ = c.fclose(f);
    }

    /// Dump a captured frame to `<dir>/f_<N>.png` and append one line to
    /// `<dir>/stats.log` with timing + overlap info.
    fn recordFrame(self: *SelectionOverlay, frame: types.ImageBuffer, overlap: u32, score: f64, confident: bool, total: u32) void {
        const dir = self.frame_dump_dir orelse return;
        const idx = self.frame_dump_count;
        self.frame_dump_count += 1;

        var pbuf: [512]u8 = undefined;
        const pfile = std.fmt.bufPrint(&pbuf, "{s}/f_{d:0>6}.png", .{ dir, idx }) catch return;
        pbuf[pfile.len] = 0;
        var png_buf = util.PngBufferWriter.init(self.allocator, 1024 * 1024) catch return;
        defer png_buf.deinit();
        png.writePng(self.allocator, png_buf.writer(), frame) catch return;
        util.writeFile(pfile, png_buf.items()) catch {};

        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        const ms: u64 = @as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000_000;
        const delta: u64 = if (self.last_dump_ms != 0) ms -| self.last_dump_ms else 0;
        self.last_dump_ms = ms;

        var sbuf: [512]u8 = undefined;
        const slog = std.fmt.bufPrint(&sbuf, "{s}/stats.log", .{dir}) catch return;
        sbuf[slog.len] = 0;

        var line: [256]u8 = undefined;
        const l = std.fmt.bufPrint(&line, "frame={d} dt_ms={d} overlap={d} score={d:.3} conf={d} total={d}\n", .{
            idx, delta, overlap, score, @intFromBool(confident), total,
        }) catch return;
        const f = c.fopen(@ptrCast(slog.ptr), "a");
        if (f == null) return;
        _ = c.fwrite(l.ptr, 1, l.len, f);
        _ = c.fclose(f);
    }

    fn firstCapture(self: *SelectionOverlay) void {
        const rect = self.getSelection() orelse return;
        if (backend.streamRequiresSetup()) {
            backend.startStream(self.allocator) catch |err| {
                std.debug.print("ScreenCast capture failed to start: {}\n", .{err});
                return;
            };
        }
        var img = self.captureContentStreaming(rect) catch |err| {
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
        self.rememberSignature(img);
        self.recordFrame(img, 0, 0.0, false, img.height);
        std.debug.print("Scroll capture started: frame 1 = {d}x{d}\n", .{ img.width, img.height });
    }

    /// Stitch a freshly-captured frame onto the accumulated buffer. The frame's
    /// pixels are copied, so the caller keeps ownership of `frame`.
    fn stitchFrame(self: *SelectionOverlay, frame: types.ImageBuffer) void {
        const prev = self.accumulated orelse return;
        const stitched = stitch.stitchTwoImages(self.allocator, prev, frame, .{}) catch |err| {
            std.debug.print("Stitch failed: {}\n", .{err});
            return;
        };

        // Keep the pre-stitch image for one-level undo (do not free `prev`).
        self.disposePrevAccumulated();
        self.prev_accumulated = prev;
        self.accumulated = stitched.image;
        self.last_result = stitched.result;
        self.last_confident = stitched.result.confident;
        if (self.stitch_results) |*res| {
            res.append(self.allocator, stitched.result) catch {};
        }
        self.frame_count += 1;
        self.dirty = true;
        self.recordFrame(frame, stitched.result.overlap, stitched.result.score, stitched.result.confident, self.accumulated.?.height);

        std.debug.print(
            "Frame {d}: overlap={d}px score={d:.2} confident={} total={d}px\n",
            .{ self.frame_count, stitched.result.overlap, stitched.result.score, stitched.result.confident, self.accumulated.?.height },
        );
    }

    /// Undo the most recent stitch: restore the image from before the last
    /// frame, drop the last overlap result, and resume from there.
    fn undoLastFrame(self: *SelectionOverlay) void {
        const prev = self.prev_accumulated orelse return;
        if (self.accumulated) |*img| img.deinit(self.allocator);
        self.accumulated = prev;
        self.prev_accumulated = null;
        if (self.stitch_results) |*res| {
            if (res.items.len > 0) _ = res.pop();
        }
        if (self.frame_count > 1) self.frame_count -= 1;
        if (self.stitch_results) |res| {
            self.last_result = if (res.items.len > 0) res.items[res.items.len - 1] else null;
            self.last_confident = if (self.last_result) |r| r.confident else false;
        }
        self.dirty = true;
    }

    fn togglePause(self: *SelectionOverlay) void {
        self.scroll_paused = !self.scroll_paused;
        self.dirty = true;
    }

    fn captureAndStitch(self: *SelectionOverlay) void {
        if (!self.first_capture_done) {
            self.firstCapture();
            return;
        }
        const rect = self.getSelection() orelse return;
        var new_img = self.captureContentStreaming(rect) catch |err| {
            std.debug.print("Frame capture failed: {}\n", .{err});
            return;
        };
        defer new_img.deinit(self.allocator);
        self.stitchFrame(new_img);
        self.rememberSignature(new_img);
    }

    /// Store a decimated grayscale signature of the most recent view so the
    /// auto-capture loop can tell cheaply whether the content scrolled.
    fn rememberSignature(self: *SelectionOverlay, img: types.ImageBuffer) void {
        if (self.last_sig) |s| self.allocator.free(s);
        self.last_sig = frameSignature(self.allocator, img, SIG_STEP) catch null;
    }

    /// Auto-capture tick: grab a frame and decide whether it's worth stitching.
    ///
    /// The decision is shift-based and thus adaptive to scroll speed: we
    /// estimate how far the view actually scrolled (in pixels) from a
    /// downsampled signature, and only stitch once it has moved
    /// MIN_SHIFT_RATIO of the frame height — giving a stable ~60% overlap
    /// regardless of whether the user scrolls fast or slow.
    fn maybeAutoCapture(self: *SelectionOverlay) void {
        if (self.scroll_paused) return;
        if (!self.first_capture_done) return;
        if (self.accumulated) |acc| {
            if (acc.height >= MAX_SCROLL_PX) return;
        }
        const rect = self.getSelection() orelse return;
        var frame = self.captureContentStreaming(rect) catch return;

        const sig = frameSignature(self.allocator, frame, SIG_STEP) catch {
            frame.deinit(self.allocator);
            return;
        };

        if (self.last_sig) |prev| {
            const sig_w = frame.width / SIG_STEP;
            const sig_h = frame.height;
            const min_shift_px: u32 = @intFromFloat(@as(f64, @floatFromInt(frame.height)) * MIN_SHIFT_RATIO);
            const min_shift_rows = @max(1, min_shift_px);
            if (!scrolledPastMin(prev, sig, sig_w, sig_h, min_shift_rows)) {
                // Not scrolled enough yet — the view is still aligned at some
                // small shift, so keep waiting.
                self.allocator.free(sig);
                frame.deinit(self.allocator);
                return;
            }
        }

        self.stitchFrame(frame);
        frame.deinit(self.allocator);
        if (self.last_sig) |prev| self.allocator.free(prev);
        self.last_sig = sig;
    }
};

// ---- Icon drawing ----
fn iconSvg(kind: BtnKind) ?[]const u8 {
    return switch (kind) {
        .tool_pencil => icons.pen,
        .tool_rect => icons.square,
        .tool_ellipse => icons.circle,
        .tool_line => icons.slash,
        .tool_arrow => icons.arrow,
        .tool_mosaic => icons.mosaic,
        .tool_text => icons.letter_a,
        .undo => icons.recall,
        .save, .strip_save => icons.save,
        .copy, .strip_copy => icons.copy,
        .scroll => icons.scroll,
        .exit, .strip_cancel => null,
    };
}

fn drawIcon(cr: ?*c.cairo_t, kind: BtnKind, bx: f64, by: f64, s: f64, rgb: svg.Rgb) void {
    if (iconSvg(kind)) |data| {
        // Center a consistent ICON-sized box in the button. Mosaic's viewBox
        // is nearly full-bleed, so shrink it slightly to match the line icons
        // whose strokes sit inset from the viewBox edges.
        const factor: f64 = if (kind == .tool_mosaic) 0.85 else 1.0;
        const sk = ICON * factor;
        svg.render(cr, data, bx + (s - sk) / 2.0, by + (s - sk) / 2.0, sk, rgb);
        return;
    }

    // Only .exit / .strip_cancel have no SVG and fall back to a drawn X.
    const cx = bx + s / 2.0;
    const cy = by + s / 2.0;
    c.cairo_set_source_rgba(cr, rgb.r, rgb.g, rgb.b, 1.0);
    c.cairo_set_line_width(cr, 2.0);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    c.cairo_move_to(cr, cx - 7, cy - 7);
    c.cairo_line_to(cr, cx + 7, cy + 7);
    c.cairo_move_to(cr, cx - 7, cy + 7);
    c.cairo_line_to(cr, cx + 7, cy - 7);
    _ = c.cairo_stroke(cr);
}

// ---- Scroll control bar helpers (GNOME) ----

const ControlBtn = enum { undo, pause, done };

fn controlButtons() struct { done: BtnRect, pause: BtnRect, undo: BtnRect } {
    const y: f64 = 440 - 12 - 30;
    const btn_w: f64 = 60;
    const gap: f64 = 6;
    const total: f64 = 3 * btn_w + 2 * gap;
    const x0: f64 = (220 - total) / 2;
    const x_undo = x0;
    const x_pause = x0 + btn_w + gap;
    const x_done = x0 + 2 * (btn_w + gap);
    return .{
        .undo = .{ .x = x_undo, .y = y, .w = btn_w, .h = 30 },
        .pause = .{ .x = x_pause, .y = y, .w = btn_w, .h = 30 },
        .done = .{ .x = x_done, .y = y, .w = btn_w, .h = 30 },
    };
}

fn controlButtonAt(px: f64, py: f64) ?ControlBtn {
    const b = controlButtons();
    if (px >= b.done.x and px <= b.done.x + b.done.w and py >= b.done.y and py <= b.done.y + b.done.h) return .done;
    if (px >= b.pause.x and px <= b.pause.x + b.pause.w and py >= b.pause.y and py <= b.pause.y + b.pause.h) return .pause;
    if (px >= b.undo.x and px <= b.undo.x + b.undo.w and py >= b.undo.y and py <= b.undo.y + b.undo.h) return .undo;
    return null;
}

fn drawControlButton(cr: ?*c.cairo_t, r: BtnRect, label: []const u8) void {
    c.cairo_set_source_rgba(cr, 0.24, 0.24, 0.24, 1);
    c.cairo_rectangle(cr, r.x, r.y, r.w, r.h);
    _ = c.cairo_fill(cr);
    c.cairo_set_source_rgba(cr, 0.5, 0.5, 0.5, 1);
    c.cairo_set_line_width(cr, 1);
    c.cairo_rectangle(cr, r.x + 0.5, r.y + 0.5, r.w - 1, r.h - 1);
    _ = c.cairo_stroke(cr);

    c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_NORMAL);
    c.cairo_set_font_size(cr, 13);
    c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
    var te: c.cairo_text_extents_t = undefined;
    _ = c.cairo_text_extents(cr, @ptrCast(label.ptr), &te);
    const tx = r.x + (r.w - te.width) / 2.0 - te.x_bearing;
    const ty = r.y + (r.h - te.height) / 2.0 - te.y_bearing;
    c.cairo_move_to(cr, tx, ty);
    _ = c.cairo_show_text(cr, @ptrCast(label.ptr));
}

// ---- Callbacks ----
fn pointerEnter(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, surface: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    self.pointer_serial = serial;
    self.pointer_on_control = (surface != null and surface == self.control.wl_surface);
    self.pointer_x = @as(f64, @floatFromInt(sx)) / 256.0;
    self.pointer_y = @as(f64, @floatFromInt(sy)) / 256.0;
    self.applyCursor();
}
fn pointerLeave(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    self.pointer_on_control = false;
}
fn pointerMotion(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    const px = @as(f64, @floatFromInt(sx)) / 256.0;
    const py = @as(f64, @floatFromInt(sy)) / 256.0;
    self.pointer_x = px;
    self.pointer_y = py;
    switch (self.state) {
        .Selecting => {
            self.sel_end_x = px;
            self.sel_end_y = py;
            self.dirty = true;
        },
        .Annotating => {
            if (self.dragging_toolbar) {
                self.toolbar_ox = px - self.drag_grab_dx;
                self.toolbar_oy = py - self.drag_grab_dy;
                self.dirty = true;
            } else if (self.dragging_slider) |sl| {
                self.updateSlider(sl, px);
            } else if (self.draft != null) {
                self.updateDraft(px, py);
            }
        },
        else => {},
    }
}

fn pointerButton(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, _: u32, button: u32, state: u32) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    const pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED;

    // Scroll preview panel (GNOME): buttons are clickable; a drag anywhere else
    // starts an interactive move so the user can slide the panel out of the way.
    if (self.state == .ScrollingCapture and self.control_active and self.pointer_on_control) {
        if (!pressed) return;
        if (button == 272) {
            if (controlButtonAt(self.pointer_x, self.pointer_y)) |btn| {
                switch (btn) {
                    .done => {
                        self.pending_action = .ScrollSS;
                        self.state = .Done;
                    },
                    .pause => self.togglePause(),
                    .undo => self.undoLastFrame(),
                }
            } else if (self.control.xdg_toplevel) |tl| {
                c.xdg_toplevel_move(tl, self.conn.seat, serial);
            }
        } else if (button == 273) {
            self.exitProgram();
        }
        return;
    }

    if (button != 272) return;
    self.dirty = true;
    const px = self.pointer_x;
    const py = self.pointer_y;
    switch (self.state) {
        .Idle => {
            if (pressed) {
                self.state = .Selecting;
                self.sel_start_x = px;
                self.sel_start_y = py;
                self.sel_end_x = px;
                self.sel_end_y = py;
            }
        },
        .Selecting => {
            if (!pressed) {
                self.state = .Annotating;
                self.applyCursor();
                self.captureBase();
            }
        },
        .Annotating => {
            if (pressed) {
                if (self.hitTestToolbar(px, py)) |kind| {
                    self.handleToolbarButton(kind);
                } else if (self.active_tool != null) {
                    if (self.hitSubToolbar(px, py)) |hit| {
                        switch (hit) {
                            .size => {
                                self.dragging_slider = .size;
                                self.updateSlider(.size, px);
                            },
                            .alpha => {
                                self.dragging_slider = .alpha;
                                self.updateSlider(.alpha, px);
                            },
                            .color => |i| {
                                self.tool_color = SWATCH_COLORS[i];
                                self.dirty = true;
                            },
                            .mode => |i| {
                                self.mosaic_mode = mosaicModeAt(i);
                                self.dirty = true;
                            },
                        }
                    } else if (self.hitToolbarBackground(px, py)) {
                        self.dragging_toolbar = true;
                        self.drag_grab_dx = px - self.toolbar_ox;
                        self.drag_grab_dy = py - self.toolbar_oy;
                    } else if (self.pointInSelection(px, py)) {
                        self.startDraw(px, py);
                    } else {
                        self.restartSelection();
                    }
                } else {
                    if (self.hitToolbarBackground(px, py)) {
                        self.dragging_toolbar = true;
                        self.drag_grab_dx = px - self.toolbar_ox;
                        self.drag_grab_dy = py - self.toolbar_oy;
                    } else {
                        self.restartSelection();
                    }
                }
            } else {
                if (self.dragging_toolbar) {
                    self.dragging_toolbar = false;
                } else if (self.dragging_slider != null) {
                    self.dragging_slider = null;
                } else if (self.draft != null) {
                    self.commitDraft();
                }
            }
        },
        .ScrollingCapture => {
            if (pressed) {
                if (self.hitTestStrip(px, py)) |kind| {
                    switch (kind) {
                        .strip_save => {
                            self.pending_action = .ScrollSS;
                            self.state = .Done;
                            self.setInteractiveInputRegion();
                        },
                        .strip_copy => {
                            self.pending_action = .ScrollCopy;
                            self.state = .Done;
                            self.setInteractiveInputRegion();
                        },
                        .strip_cancel => self.exitProgram(),
                        else => {},
                    }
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

    // Text annotation captures keys first.
    if (self.editing_text) {
        if (imeLog()) std.debug.print("[kbd] key={d} preedit_len={d} ime_active={d}\n", .{ key, self.preedit.items.len, @intFromBool(self.ime_active) });
        if (key == 1) {
            self.cancelTextEditing();
        } else if (key == 28) {
            // Enter commits the annotation; if an IME is still composing, fcitx
            // consumes that Enter first and the preedit clears before re-Enter.
            if (self.preedit.items.len == 0) self.commitText();
        } else if (key == 14) {
            // Backspace deletes the last committed character. In passthrough
            // (English/direct) mode fcitx forwards the key to us, so handle it
            // here rather than relying solely on delete_surrounding_text.
            if (self.preedit.items.len == 0) self.deleteLastChar();
        } else if (mapKeyToChar(key)) |ch| {
            self.text_buf.append(self.allocator, ch) catch {};
        }
        return;
    }

    switch (self.state) {
        .ScrollingCapture => {
            if (key == 1) {
                self.exitProgram();
            } else if (key == 28) {
                self.pending_action = .ScrollSS;
                self.state = .Done;
                self.setInteractiveInputRegion();
            }
        },
        .Annotating => {
            if (key == 1) {
                self.discardDraft();
                self.cancelTextEditing();
                self.exitProgram();
            } else if (key == 28) {
                self.discardDraft();
                self.pending_action = .Save;
                self.state = .Done;
            }
        },
        .Idle, .Selecting => {
            if (key == 1) self.exitProgram();
        },
        .Done => {},
    }
}
fn keyboardModifiers(_: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
fn keyboardRepeatInfo(_: ?*anyopaque, _: ?*c.wl_keyboard, _: i32, _: i32) callconv(.c) void {}
const keyboardListener = c.wl_keyboard_listener{ .keymap = keyboardKeymap, .enter = keyboardEnter, .leave = keyboardLeave, .key = keyboardKey, .modifiers = keyboardModifiers, .repeat_info = keyboardRepeatInfo };

// ---- zwp_text_input_v3 (IME / fcitx) ----
fn textInputEnter(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: ?*c.wl_surface) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (imeLog()) std.debug.print("[ime] enter\n", .{});
    self.ime_focused = true;
    if (self.editing_text) self.enableIme();
}
fn textInputLeave(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: ?*c.wl_surface) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (imeLog()) std.debug.print("[ime] leave\n", .{});
    self.ime_focused = false;
    self.ime_active = false;
    self.preedit.clearRetainingCapacity();
    self.dirty = true;
}
fn textInputPreedit(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8, _: i32, _: i32) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (imeLog()) std.debug.print("[ime] preedit '{s}'\n", .{std.mem.span(text)});
    self.preedit.clearRetainingCapacity();
    self.preedit.appendSlice(self.allocator, std.mem.span(text)) catch {};
    self.dirty = true;
}
fn textInputCommit(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (imeLog()) std.debug.print("[ime] commit '{s}'\n", .{std.mem.span(text)});
    self.preedit.clearRetainingCapacity();
    self.text_buf.appendSlice(self.allocator, std.mem.span(text)) catch {};
    self.sendSurrounding();
    self.dirty = true;
}
fn textInputDelete(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, before: u32, after: u32) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (imeLog()) std.debug.print("[ime] delete before={d} after={d}\n", .{ before, after });
    self.popUtf8Back(before);
    self.sendSurrounding();
    self.dirty = true;
}
fn textInputDone(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, serial: u32) callconv(.c) void {
    const self: *SelectionOverlay = @ptrCast(@alignCast(data));
    if (imeLog()) std.debug.print("[ime] done serial={d}\n", .{serial});
    self.dirty = true;
}
const textInputListener = c.zwp_text_input_v3_listener{
    .enter = textInputEnter,
    .leave = textInputLeave,
    .preedit_string = textInputPreedit,
    .commit_string = textInputCommit,
    .delete_surrounding_text = textInputDelete,
    .done = textInputDone,
    .action = null,
    .language = null,
    .preedit_hint = null,
};

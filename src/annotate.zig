const std = @import("std");
const types = @import("types.zig");
const c = @import("c");

/// Annotation tool kinds shown in the Annotating toolbar.
pub const Kind = enum { pencil, rect, ellipse, line, arrow, mosaic, text };

/// Blur/fill strategy used by the mosaic tool.
pub const MosaicMode = enum { block_mean, blur, solid };

pub const Color = struct { r: u8, g: u8, b: u8 };

fn fcolor(v: u8) f64 {
    return @as(f64, @floatFromInt(v)) / 255.0;
}

fn fpoint(v: i32) f64 {
    return @as(f64, @floatFromInt(v));
}

/// A committed annotation. `points` and `text` (when present) are owned.
pub const Annotation = struct {
    kind: Kind,
    points: []types.Point,
    color: Color,
    alpha: f64,
    width: f64,
    text: ?[]u8,
    mosaic_mode: MosaicMode = .block_mean,

    pub fn deinit(self: *Annotation, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        if (self.text) |t| allocator.free(t);
        self.points = &.{};
        self.text = null;
    }
};

/// An in-progress annotation. Points grow while the pointer moves.
pub const Draft = struct {
    kind: Kind,
    points: std.ArrayList(types.Point),
    color: Color,
    alpha: f64,
    width: f64,
    mosaic_mode: MosaicMode,

    pub fn init(kind: Kind, p: types.Point, color: Color, alpha: f64, width: f64, mosaic_mode: MosaicMode, allocator: std.mem.Allocator) !Draft {
        var pts = try std.ArrayList(types.Point).initCapacity(allocator, 64);
        errdefer pts.deinit(allocator);
        try pts.append(allocator, p);
        return .{ .kind = kind, .points = pts, .color = color, .alpha = alpha, .width = width, .mosaic_mode = mosaic_mode };
    }

    pub fn deinit(self: *Draft, allocator: std.mem.Allocator) void {
        self.points.deinit(allocator);
    }
};

fn minPt(a: types.Point, b: types.Point) [2]f64 {
    return .{ @min(fpoint(a.x), fpoint(b.x)), @min(fpoint(a.y), fpoint(b.y)) };
}
fn maxPt(a: types.Point, b: types.Point) [2]f64 {
    return .{ @max(fpoint(a.x), fpoint(b.x)), @max(fpoint(a.y), fpoint(b.y)) };
}

fn ellipsePath(cr: ?*c.cairo_t, cx: f64, cy: f64, rx: f64, ry: f64) void {
    const n = 72;
    c.cairo_move_to(cr, cx + rx, cy);
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        c.cairo_line_to(cr, cx + rx * @cos(a), cy + ry * @sin(a));
    }
    c.cairo_close_path(cr);
}

fn arrowHead(cr: ?*c.cairo_t, p0: types.Point, p1: types.Point, width: f64) void {
    const dx = fpoint(p1.x) - fpoint(p0.x);
    const dy = fpoint(p1.y) - fpoint(p0.y);
    const len = std.math.hypot(dx, dy);
    if (len < 1.0) return;
    const ux = dx / len;
    const uy = dy / len;
    const hlen = @max(9.0, width * 3.0);
    const px = -uy * hlen * 0.45;
    const py = ux * hlen * 0.45;
    const tipx = fpoint(p1.x);
    const tipy = fpoint(p1.y);
    const bx = tipx - ux * hlen;
    const by = tipy - uy * hlen;
    c.cairo_move_to(cr, tipx, tipy);
    c.cairo_line_to(cr, bx + px, by + py);
    c.cairo_move_to(cr, tipx, tipy);
    c.cairo_line_to(cr, bx - px, by - py);
}

fn drawText(cr: ?*c.cairo_t, anchor: types.Point, width: f64, text: []const u8) void {
    var buf: [256]u8 = undefined;
    const n = @min(text.len, 255);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    c.cairo_select_font_face(cr, "Noto Sans CJK SC", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
    c.cairo_set_font_size(cr, @max(12.0, width * 2.0));
    c.cairo_move_to(cr, fpoint(anchor.x), fpoint(anchor.y));
    _ = c.cairo_show_text(cr, @ptrCast(buf[0..].ptr));
}

/// Advance (in surface pixels) of `text` with the text-annotation font, so
/// callers can place the caret or preedit after the committed text.
pub fn textAdvance(cr: ?*c.cairo_t, width: f64, text: []const u8) f64 {
    var buf: [256]u8 = undefined;
    const n = @min(text.len, 255);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    c.cairo_select_font_face(cr, "Noto Sans CJK SC", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
    c.cairo_set_font_size(cr, @max(12.0, width * 2.0));
    var ext: c.cairo_text_extents_t = undefined;
    _ = c.cairo_text_extents(cr, @ptrCast(buf[0..].ptr), &ext);
    return ext.x_advance;
}

/// Draw the blinking insertion caret used while a text annotation is being
/// typed. Positioned right after the current text's advance.
pub fn drawTextCursor(cr: ?*c.cairo_t, anchor: types.Point, width: f64, text: []const u8, color: Color, alpha: f64) void {
    var buf: [256]u8 = undefined;
    const n = @min(text.len, 255);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    c.cairo_select_font_face(cr, "Noto Sans CJK SC", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
    const font_size = @max(12.0, width * 2.0);
    c.cairo_set_font_size(cr, font_size);
    var ext: c.cairo_text_extents_t = undefined;
    _ = c.cairo_text_extents(cr, @ptrCast(buf[0..].ptr), &ext);
    const x = fpoint(anchor.x) + ext.x_advance + 2.0;
    const y = fpoint(anchor.y);
    c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha);
    c.cairo_set_line_width(cr, @max(1.2, width * 0.2));
    c.cairo_move_to(cr, x, y - font_size * 0.75);
    c.cairo_line_to(cr, x, y + font_size * 0.15);
    _ = c.cairo_stroke(cr);
}

/// Draw an annotation (or draft) with Cairo. Used both for the live overlay
/// preview and (via compositeAll) for baking annotations into the final image.
/// `points` are absolute overlay/screen coordinates.
pub fn drawAnnotation(
    cr: ?*c.cairo_t,
    kind: Kind,
    points: []const types.Point,
    color: Color,
    alpha: f64,
    width: f64,
    text: ?[]const u8,
    mosaic_mode: MosaicMode,
) void {
    if (kind == .text) {
        c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha);
        const anchor = if (points.len > 0) points[0] else types.Point{ .x = 0, .y = 0 };
        drawText(cr, anchor, width, text orelse "");
        return;
    }

    if (points.len == 0) return;
    if (points.len == 1) {
        // Immediate single-point feedback while a shape is being dragged.
        c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha);
        c.cairo_arc(cr, fpoint(points[0].x), fpoint(points[0].y), @max(1.5, width / 2.0), 0.0, 2.0 * std.math.pi);
        _ = c.cairo_fill(cr);
        return;
    }

    c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha);

    switch (kind) {
        .pencil => {
            c.cairo_set_line_width(cr, width);
            c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
            c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
            c.cairo_move_to(cr, fpoint(points[0].x), fpoint(points[0].y));
            for (points[1..]) |p| {
                c.cairo_line_to(cr, fpoint(p.x), fpoint(p.y));
            }
            _ = c.cairo_stroke(cr);
        },
        .line => {
            c.cairo_set_line_width(cr, width);
            c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
            c.cairo_move_to(cr, fpoint(points[0].x), fpoint(points[0].y));
            c.cairo_line_to(cr, fpoint(points[points.len - 1].x), fpoint(points[points.len - 1].y));
            _ = c.cairo_stroke(cr);
        },
        .arrow => {
            c.cairo_set_line_width(cr, width);
            c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
            c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
            const p0 = points[0];
            const p1 = points[points.len - 1];
            c.cairo_move_to(cr, fpoint(p0.x), fpoint(p0.y));
            c.cairo_line_to(cr, fpoint(p1.x), fpoint(p1.y));
            arrowHead(cr, p0, p1, width);
            _ = c.cairo_stroke(cr);
        },
        .rect => {
            const lo = minPt(points[0], points[points.len - 1]);
            const hi = maxPt(points[0], points[points.len - 1]);
            c.cairo_set_line_width(cr, width);
            c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
            c.cairo_rectangle(cr, lo[0], lo[1], hi[0] - lo[0], hi[1] - lo[1]);
            _ = c.cairo_stroke(cr);
        },
        .ellipse => {
            const lo = minPt(points[0], points[points.len - 1]);
            const hi = maxPt(points[0], points[points.len - 1]);
            const cx = (lo[0] + hi[0]) / 2.0;
            const cy = (lo[1] + hi[1]) / 2.0;
            const rx = (hi[0] - lo[0]) / 2.0;
            const ry = (hi[1] - lo[1]) / 2.0;
            c.cairo_set_line_width(cr, width);
            ellipsePath(cr, cx, cy, rx, ry);
            _ = c.cairo_stroke(cr);
        },
        .mosaic => {
            // Live preview only: a hint of the chosen strategy. The real
            // blur/fill is applied to the base pixels by compositeAll.
            const lo = minPt(points[0], points[points.len - 1]);
            const hi = maxPt(points[0], points[points.len - 1]);
            const w = hi[0] - lo[0];
            const h = hi[1] - lo[1];
            switch (mosaic_mode) {
                .block_mean => {
                    c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha * 0.25);
                    c.cairo_rectangle(cr, lo[0], lo[1], w, h);
                    _ = c.cairo_fill(cr);
                    c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha);
                    c.cairo_set_line_width(cr, 1.0);
                    const bs = @as(f64, @floatFromInt(mosaicBlock(width)));
                    var gy = lo[1];
                    while (gy <= hi[1]) : (gy += bs) {
                        c.cairo_move_to(cr, lo[0], gy);
                        c.cairo_line_to(cr, hi[0], gy);
                    }
                    var gx = lo[0];
                    while (gx <= hi[0]) : (gx += bs) {
                        c.cairo_move_to(cr, gx, lo[1]);
                        c.cairo_line_to(cr, gx, hi[1]);
                    }
                    _ = c.cairo_stroke(cr);
                },
                .blur => {
                    c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha * 0.35);
                    c.cairo_rectangle(cr, lo[0], lo[1], w, h);
                    _ = c.cairo_fill(cr);
                },
                .solid => {
                    c.cairo_set_source_rgba(cr, fcolor(color.r), fcolor(color.g), fcolor(color.b), alpha);
                    c.cairo_rectangle(cr, lo[0], lo[1], w, h);
                    _ = c.cairo_fill(cr);
                },
            }
        },
        .text => unreachable,
    }
}

pub fn mosaicBlock(width: f64) i32 {
    const b: i32 = @intFromFloat(@max(2.0, width));
    return @min(b, 64);
}

fn pixelate(img: *types.ImageBuffer, p0: types.Point, p1: types.Point, origin_x: i32, origin_y: i32, width: f64) void {
    const w: i32 = @intCast(img.width);
    const h: i32 = @intCast(img.height);
    var x0 = @min(p0.x, p1.x) - origin_x;
    var y0 = @min(p0.y, p1.y) - origin_y;
    var x1 = @max(p0.x, p1.x) - origin_x;
    var y1 = @max(p0.y, p1.y) - origin_y;
    x0 = @max(0, @min(x0, w));
    y0 = @max(0, @min(y0, h));
    x1 = @max(0, @min(x1, w));
    y1 = @max(0, @min(y1, h));

    // Classic mosaic: area-average (box) downscale to a coarse cell grid,
    // then nearest-neighbor upscale — every cell is filled with the mean of
    // the pixels it covered. Round to nearest for better color fidelity.
    const block = mosaicBlock(width);
    var by = y0;
    while (by < y1) : (by += block) {
        var bx = x0;
        while (bx < x1) : (bx += block) {
            const ex = @min(bx + block, x1);
            const ey = @min(by + block, y1);
            var sum0: u64 = 0;
            var sum1: u64 = 0;
            var sum2: u64 = 0;
            var cnt: u64 = 0;
            var yy = by;
            while (yy < ey) : (yy += 1) {
                const row = img.row(@intCast(yy));
                var xx = bx;
                while (xx < ex) : (xx += 1) {
                    const i: usize = @as(usize, @intCast(xx)) * 4;
                    sum0 += row[i + 0];
                    sum1 += row[i + 1];
                    sum2 += row[i + 2];
                    cnt += 1;
                }
            }
            if (cnt == 0) continue;
            const half = cnt / 2;
            const a0: u8 = @intCast((sum0 + half) / cnt);
            const a1: u8 = @intCast((sum1 + half) / cnt);
            const a2: u8 = @intCast((sum2 + half) / cnt);
            yy = by;
            while (yy < ey) : (yy += 1) {
                const row = img.row(@intCast(yy));
                var xx = bx;
                while (xx < ex) : (xx += 1) {
                    const i: usize = @as(usize, @intCast(xx)) * 4;
                    row[i + 0] = a0;
                    row[i + 1] = a1;
                    row[i + 2] = a2;
                }
            }
        }
    }
}

fn clampRegion(img: *types.ImageBuffer, p0: types.Point, p1: types.Point, origin_x: i32, origin_y: i32) struct { x0: i32, y0: i32, x1: i32, y1: i32 } {
    const w: i32 = @intCast(img.width);
    const h: i32 = @intCast(img.height);
    const x0 = @max(0, @min(@min(p0.x, p1.x) - origin_x, w));
    const y0 = @max(0, @min(@min(p0.y, p1.y) - origin_y, h));
    const x1 = @max(0, @min(@max(p0.x, p1.x) - origin_x, w));
    const y1 = @max(0, @min(@max(p0.y, p1.y) - origin_y, h));
    return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
}

/// Gaussian-like (separable box) blur over a rectangular region. `width` is the
/// tool stroke width, reused as the blur-radius hint so a thicker stroke blurs
/// more. Physical byte order is BGRA, so channels 0/1/2 are B/G/R.
fn blur(img: *types.ImageBuffer, p0: types.Point, p1: types.Point, origin_x: i32, origin_y: i32, width: f64, allocator: std.mem.Allocator) void {
    const rgn = clampRegion(img, p0, p1, origin_x, origin_y);
    const rw = rgn.x1 - rgn.x0;
    const rh = rgn.y1 - rgn.y0;
    if (rw <= 0 or rh <= 0) return;
    const r: i32 = @max(3, @min(32, mosaicBlock(width)));

    const n = @as(usize, @intCast(rw)) * @as(usize, @intCast(rh));
    const tmp = allocator.alloc(u8, n * 4) catch return;
    defer allocator.free(tmp);
    const out = allocator.alloc(u8, n * 4) catch return;
    defer allocator.free(out);

    var yy: i32 = 0;
    while (yy < rh) : (yy += 1) {
        const src = img.row(@intCast(rgn.y0 + yy));
        var xx: i32 = 0;
        while (xx < rw) : (xx += 1) {
            const si = @as(usize, @intCast(rgn.x0 + xx)) * 4;
            const di = (@as(usize, @intCast(yy)) * @as(usize, @intCast(rw)) + @as(usize, @intCast(xx))) * 4;
            tmp[di + 0] = src[si + 0];
            tmp[di + 1] = src[si + 1];
            tmp[di + 2] = src[si + 2];
            tmp[di + 3] = src[si + 3];
        }
    }

    boxBlurH(out, tmp, rw, rh, r);
    boxBlurV(tmp, out, rw, rh, r);

    yy = 0;
    while (yy < rh) : (yy += 1) {
        const dst = img.row(@intCast(rgn.y0 + yy));
        var xx: i32 = 0;
        while (xx < rw) : (xx += 1) {
            const si = (@as(usize, @intCast(yy)) * @as(usize, @intCast(rw)) + @as(usize, @intCast(xx))) * 4;
            const di = @as(usize, @intCast(rgn.x0 + xx)) * 4;
            dst[di + 0] = tmp[si + 0];
            dst[di + 1] = tmp[si + 1];
            dst[di + 2] = tmp[si + 2];
        }
    }
}

fn boxBlurH(dst: []u8, src: []const u8, w: i32, h: i32, r: i32) void {
    var y: i32 = 0;
    while (y < h) : (y += 1) {
        const base = @as(usize, @intCast(y)) * @as(usize, @intCast(w));
        var x: i32 = 0;
        while (x < w) : (x += 1) {
            const lo = @max(0, x - r);
            const hi = @min(w - 1, x + r);
            var s0: u64 = 0;
            var s1: u64 = 0;
            var s2: u64 = 0;
            var cnt: u64 = 0;
            var xx = lo;
            while (xx <= hi) : (xx += 1) {
                const i = (base + @as(usize, @intCast(xx))) * 4;
                s0 += src[i + 0];
                s1 += src[i + 1];
                s2 += src[i + 2];
                cnt += 1;
            }
            const di = (base + @as(usize, @intCast(x))) * 4;
            const half = cnt / 2;
            dst[di + 0] = @intCast((s0 + half) / cnt);
            dst[di + 1] = @intCast((s1 + half) / cnt);
            dst[di + 2] = @intCast((s2 + half) / cnt);
            dst[di + 3] = src[di + 3];
        }
    }
}

fn boxBlurV(dst: []u8, src: []const u8, w: i32, h: i32, r: i32) void {
    const wp = @as(usize, @intCast(w));
    var x: i32 = 0;
    while (x < w) : (x += 1) {
        const xo = @as(usize, @intCast(x)) * 4;
        var y: i32 = 0;
        while (y < h) : (y += 1) {
            const lo = @max(0, y - r);
            const hi = @min(h - 1, y + r);
            var s0: u64 = 0;
            var s1: u64 = 0;
            var s2: u64 = 0;
            var cnt: u64 = 0;
            var yy = lo;
            while (yy <= hi) : (yy += 1) {
                const i = (@as(usize, @intCast(yy)) * wp) * 4 + xo;
                s0 += src[i + 0];
                s1 += src[i + 1];
                s2 += src[i + 2];
                cnt += 1;
            }
            const di = (@as(usize, @intCast(y)) * wp) * 4 + xo;
            const half = cnt / 2;
            dst[di + 0] = @intCast((s0 + half) / cnt);
            dst[di + 1] = @intCast((s1 + half) / cnt);
            dst[di + 2] = @intCast((s2 + half) / cnt);
            dst[di + 3] = src[di + 3];
        }
    }
}

/// Fill a rectangular region with the annotation color (solid mosaic).
fn solidFill(img: *types.ImageBuffer, p0: types.Point, p1: types.Point, origin_x: i32, origin_y: i32, color: Color) void {
    const rgn = clampRegion(img, p0, p1, origin_x, origin_y);
    var yy = rgn.y0;
    while (yy < rgn.y1) : (yy += 1) {
        const row = img.row(@intCast(yy));
        var xx = rgn.x0;
        while (xx < rgn.x1) : (xx += 1) {
            const i = @as(usize, @intCast(xx)) * 4;
            row[i + 0] = color.b;
            row[i + 1] = color.g;
            row[i + 2] = color.r;
        }
    }
}

/// Default fill color for the solid mosaic mode (mosaic carries no user color).
const SOLID_COLOR = Color{ .r = 0, .g = 0, .b = 0 };

/// Apply a mosaic annotation's blur/fill to `img` in place. Public so the
/// overlay can bake the effect into its live-preview base image.
pub fn applyMosaicRegion(
    img: *types.ImageBuffer,
    p0: types.Point,
    p1: types.Point,
    origin_x: i32,
    origin_y: i32,
    width: f64,
    mode: MosaicMode,
    allocator: std.mem.Allocator,
) void {
    switch (mode) {
        .block_mean => pixelate(img, p0, p1, origin_x, origin_y, width),
        .blur => blur(img, p0, p1, origin_x, origin_y, width, allocator),
        .solid => solidFill(img, p0, p1, origin_x, origin_y, SOLID_COLOR),
    }
}

/// Bake all annotations into an XRGB8888 image in place.
/// (origin_x, origin_y) is the screen coordinate of the image's top-left
/// pixel, so annotations stored in screen coordinates get the right offset.
pub fn compositeAll(
    allocator: std.mem.Allocator,
    img: *types.ImageBuffer,
    anns: []const Annotation,
    origin_x: i32,
    origin_y: i32,
) !void {
    if (anns.len == 0) return;

    // Pass 1: pixelate the base for every mosaic annotation, so strokes drawn
    // later always sit on top of the blurred region.
    var need_cairo = false;
    for (anns) |*ann| {
        if (ann.kind == .mosaic and ann.points.len >= 2) {
            applyMosaicRegion(img, ann.points[0], ann.points[1], origin_x, origin_y, ann.width, ann.mosaic_mode, allocator);
        } else {
            need_cairo = true;
        }
    }
    if (!need_cairo) return;

    const w = img.width;
    const h = img.height;
    const stride = w * 4;
    const nbytes = @as(usize, stride) * @as(usize, h);

    // Build an opaque ARGB32 copy (physical BGRA byte order on little-endian,
    // matching cairo's CAIRO_FORMAT_ARGB32) so cairo over-composition over a
    // fully-opaque base yields straight (non-premultiplied) RGB.
    const buf = try allocator.alloc(u8, nbytes);
    defer allocator.free(buf);

    for (0..h) |y| {
        const src = img.row(@intCast(y));
        const dst = buf[@as(usize, y) * @as(usize, stride)..][0..stride];
        for (0..w) |x| {
            const i: usize = @as(usize, x) * 4;
            dst[i + 0] = src[i + 0];
            dst[i + 1] = src[i + 1];
            dst[i + 2] = src[i + 2];
            dst[i + 3] = 0xFF;
        }
    }

    const surf = c.cairo_image_surface_create_for_data(buf.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(w), @intCast(h), @intCast(stride));
    defer _ = c.cairo_surface_destroy(surf);
    const cr = c.cairo_create(surf);
    defer c.cairo_destroy(cr);

    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    c.cairo_translate(cr, @as(f64, @floatFromInt(-origin_x)), @as(f64, @floatFromInt(-origin_y)));

    for (anns) |*ann| {
        if (ann.kind == .mosaic) continue;
        drawAnnotation(cr, ann.kind, ann.points, ann.color, ann.alpha, ann.width, ann.text, ann.mosaic_mode);
    }

    _ = c.cairo_surface_flush(surf);

    for (0..h) |y| {
        const dst = img.row(@intCast(y));
        const src = buf[@as(usize, y) * @as(usize, stride)..][0..stride];
        for (0..w) |x| {
            const i: usize = @as(usize, x) * 4;
            dst[i + 0] = src[i + 0];
            dst[i + 1] = src[i + 1];
            dst[i + 2] = src[i + 2];
            dst[i + 3] = 0;
        }
    }
}

test "compositeAll bakes a red stroke with origin offset" {
    const allocator = std.testing.allocator;
    const w: u32 = 40;
    const h: u32 = 30;
    const stride = w * 4;
    const data = try allocator.alloc(u8, stride * h);
    defer allocator.free(data);

    for (0..h) |y| {
        for (0..w) |x| {
            const i = y * stride + x * 4;
            data[i] = 255;
            data[i + 1] = 255;
            data[i + 2] = 255;
            data[i + 3] = 0;
        }
    }
    var img = types.ImageBuffer{ .data = data, .width = w, .height = h, .stride = stride, .format = .XRGB8888, .owned = true };

    var pts = [_]types.Point{ .{ .x = 110, .y = 110 }, .{ .x = 130, .y = 120 } };
    const anns = [_]Annotation{.{
        .kind = .rect,
        .points = &pts,
        .color = .{ .r = 255, .g = 0, .b = 0 },
        .alpha = 1.0,
        .width = 2.0,
        .text = null,
    }};

    // Image origin at (100,100) ⇒ the annotation maps to (10,10)-(30,20).
    try compositeAll(allocator, &img, &anns, 100, 100);

    // Top edge center should now be red (physical BGRA: byte0=B, byte2=R).
    const edge = img.row(10);
    const ei = 20 * 4;
    try std.testing.expect(edge[ei + 2] > 200);
    try std.testing.expect(edge[ei + 0] < 80);

    // Far interior stays white.
    const inner = img.row(15);
    const ii = 20 * 4;
    try std.testing.expect(inner[ii + 0] > 240);
    try std.testing.expect(inner[ii + 1] > 240);
    try std.testing.expect(inner[ii + 2] > 240);
}
test "mosaic solid fill and blur" {
    const allocator = std.testing.allocator;

    // Solid: a mosaic box must turn the region pure black (the fixed fill color;
    // physical BGRA, so all three channels go to 0).
    {
        const w: u32 = 20;
        const h: u32 = 14;
        const stride = w * 4;
        const data = try allocator.alloc(u8, stride * h);
        defer allocator.free(data);
        var y: u32 = 0;
        while (y < h) : (y += 1) {
            var x: u32 = 0;
            while (x < w) : (x += 1) {
                const i = y * stride + x * 4;
                data[i + 0] = 255;
                data[i + 1] = 255;
                data[i + 2] = 255;
            }
        }
        var img = types.ImageBuffer{ .data = data, .width = w, .height = h, .stride = stride, .format = .XRGB8888, .owned = false };
        var pts = [_]types.Point{ .{ .x = 4, .y = 3 }, .{ .x = 9, .y = 7 } };
        const anns = [_]Annotation{.{
            .kind = .mosaic,
            .points = &pts,
            .color = .{ .r = 255, .g = 0, .b = 0 },
            .alpha = 1.0,
            .width = 4.0,
            .text = null,
            .mosaic_mode = .solid,
        }};
        try compositeAll(allocator, &img, &anns, 0, 0);
        const row = img.row(5);
        const i = 6 * 4;
        try std.testing.expect(row[i + 0] < 10);
        try std.testing.expect(row[i + 1] < 10);
        try std.testing.expect(row[i + 2] < 10);
    }

    // Blur: must stay anchored at its absolute position even with a non-zero
    // origin, darkening a bar only where it actually is (not shifted).
    {
        const w: u32 = 30;
        const h: u32 = 10;
        const stride = w * 4;
        const data = try allocator.alloc(u8, stride * h);
        defer allocator.free(data);
        var y: u32 = 0;
        while (y < h) : (y += 1) {
            var x: u32 = 0;
            while (x < w) : (x += 1) {
                const i = y * stride + x * 4;
                const v: u8 = if (x >= 18 and x < 22) 40 else 255;
                data[i + 0] = v;
                data[i + 1] = v;
                data[i + 2] = v;
            }
        }
        var img = types.ImageBuffer{ .data = data, .width = w, .height = h, .stride = stride, .format = .XRGB8888, .owned = false };
        // Image origin at screen (10,0); the dark bar sits at local x=18..21.
        // Blur box screen x=26..33 => local x=16..23 (contains the bar). Radius 4.
        var pts = [_]types.Point{ .{ .x = 26, .y = 1 }, .{ .x = 33, .y = 8 } };
        const anns = [_]Annotation{.{
            .kind = .mosaic,
            .points = &pts,
            .color = .{ .r = 0, .g = 0, .b = 0 },
            .alpha = 1.0,
            .width = 4.0,
            .text = null,
            .mosaic_mode = .blur,
        }};
        try compositeAll(allocator, &img, &anns, 10, 0);
        const row = img.row(5);
        try std.testing.expect(row[19 * 4 + 0] < 200); // bar center blurred dark
        try std.testing.expect(row[14 * 4 + 0] > 240); // far from bar stays white
    }
}

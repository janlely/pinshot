const std = @import("std");
const types = @import("types.zig");
const c = @import("c");

/// Annotation tool kinds shown in the Annotating toolbar.
pub const Kind = enum { pencil, rect, ellipse, line, arrow, mosaic, text };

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

    pub fn init(kind: Kind, p: types.Point, color: Color, alpha: f64, width: f64, allocator: std.mem.Allocator) !Draft {
        var pts = try std.ArrayList(types.Point).initCapacity(allocator, 64);
        errdefer pts.deinit(allocator);
        try pts.append(allocator, p);
        return .{ .kind = kind, .points = pts, .color = color, .alpha = alpha, .width = width };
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
    c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
    c.cairo_set_font_size(cr, @max(12.0, width * 2.0));
    c.cairo_move_to(cr, fpoint(anchor.x), fpoint(anchor.y));
    _ = c.cairo_show_text(cr, @ptrCast(buf[0..].ptr));
}

/// Draw the blinking insertion caret used while a text annotation is being
/// typed. Positioned right after the current text's advance.
pub fn drawTextCursor(cr: ?*c.cairo_t, anchor: types.Point, width: f64, text: []const u8, color: Color, alpha: f64) void {
    var buf: [256]u8 = undefined;
    const n = @min(text.len, 255);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    c.cairo_select_font_face(cr, "Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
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
) void {
    if (kind == .text) {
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
            // Live preview only: a translucent fill + grid hint. The real
            // pixelation is applied to the base pixels by compositeAll.
            const lo = minPt(points[0], points[points.len - 1]);
            const hi = maxPt(points[0], points[points.len - 1]);
            const w = hi[0] - lo[0];
            const h = hi[1] - lo[1];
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
            pixelate(img, ann.points[0], ann.points[1], origin_x, origin_y, ann.width);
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
        drawAnnotation(cr, ann.kind, ann.points, ann.color, ann.alpha, ann.width, ann.text);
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
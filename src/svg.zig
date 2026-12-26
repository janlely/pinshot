const std = @import("std");
const c = @import("c");

/// Minimal SVG renderer for the small Lucide-style icons in `icons/`.
/// Supports the subset those files use: `<path d>`, `<circle>`, `<rect>`,
/// with commands M/m L/l H/h V/v A/a Z/z (arcs tessellated to segments).
/// The icon is drawn centered in a `size`×`size` square in the given color.

pub const Rgb = struct { r: f64, g: f64, b: f64 };

const Pt = struct { x: f64, y: f64 };

const Op = union(enum) { mov: Pt, lin: Pt, close: void };

const MAX_OPS = 512;

pub fn render(cr: ?*c.cairo_t, svg: []const u8, bx: f64, by: f64, size: f64, rgb: Rgb) void {
    const root = rootTag(svg);
    const vb = viewBox(root);
    if (vb[2] <= 0 or vb[3] <= 0) return;

    const scale = size / @max(vb[2], vb[3]);
    const cx = bx + size / 2.0;
    const cy = by + size / 2.0;

    c.cairo_save(cr);
    c.cairo_translate(cr, cx, cy);
    c.cairo_scale(cr, scale, scale);
    c.cairo_translate(cr, -(vb[0] + vb[2] / 2.0), -(vb[1] + vb[3] / 2.0));

    c.cairo_set_source_rgba(cr, rgb.r, rgb.g, rgb.b, 1.0);
    c.cairo_set_line_width(cr, 2.0);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);

    var ops: [MAX_OPS]Op = undefined;
    const root_fill = attr(root, "fill");
    const root_stroke = attr(root, "stroke");
    var rest = svg;
    while (std.mem.indexOfScalar(u8, rest, '<')) |open| {
        rest = rest[open + 1 ..];
        if (rest.len == 0) break;
        if (rest[0] == '/') continue;
        if (rest[0] == '?' or rest[0] == '!') continue;
        const close = std.mem.indexOfScalar(u8, rest, '>') orelse break;
        const tag = rest[0..close];
        rest = rest[close + 1 ..];
        drawElement(cr, tag, &ops, root_fill, root_stroke);
    }

    c.cairo_restore(cr);
}

/// Return the root `<svg ...>` tag content (between "<svg" and its ">").
fn rootTag(svg: []const u8) []const u8 {
    const open = std.mem.indexOf(u8, svg, "<svg") orelse return svg;
    const rest = svg[open + 1 ..];
    const close = std.mem.indexOfScalar(u8, rest, '>') orelse return svg;
    return rest[0..close];
}

fn drawElement(cr: ?*c.cairo_t, tag: []const u8, ops: *[MAX_OPS]Op, root_fill: ?[]const u8, root_stroke: ?[]const u8) void {
    const name_end = std.mem.indexOfScalar(u8, tag, ' ') orelse tag.len;
    const name = tag[0..name_end];

    var n: usize = 0;
    if (std.mem.eql(u8, name, "path")) {
        const d = attr(tag, "d") orelse return;
        parseD(d, ops, &n);
    } else if (std.mem.eql(u8, name, "circle")) {
        const cxp = num(attr(tag, "cx") orelse return) orelse return;
        const cyp = num(attr(tag, "cy") orelse return) orelse return;
        const r = num(attr(tag, "r") orelse return) orelse return;
        buildCircle(ops, &n, cxp, cyp, r);
    } else if (std.mem.eql(u8, name, "rect")) {
        const x = num(attr(tag, "x") orelse return) orelse return;
        const y = num(attr(tag, "y") orelse return) orelse return;
        const w = num(attr(tag, "width") orelse return) orelse return;
        const h = num(attr(tag, "height") orelse return) orelse return;
        buildRect(ops, &n, x, y, w, h);
    } else return;

    if (n == 0) return;
    replay(cr, ops[0..n]);

    // Stroke/fill can be set on the element or inherited from the root <svg>.
    const stroke = attr(tag, "stroke") orelse root_stroke;
    const fill = attr(tag, "fill") orelse root_fill;
    if (stroke) |s| {
        if (std.mem.eql(u8, s, "currentColor")) _ = c.cairo_stroke(cr);
    } else if (fill) |f| {
        // Mosaic icons hardcode a black fill; treat it as the current color.
        if (std.mem.eql(u8, f, "#000000")) _ = c.cairo_fill(cr);
    }
}

fn replay(cr: ?*c.cairo_t, ops: []const Op) void {
    for (ops) |op| switch (op) {
        .mov => |p| c.cairo_move_to(cr, p.x, p.y),
        .lin => |p| c.cairo_line_to(cr, p.x, p.y),
        .close => c.cairo_close_path(cr),
    };
}

fn buildCircle(ops: *[MAX_OPS]Op, n: *usize, cx: f64, cy: f64, r: f64) void {
    const segs = 40;
    var i: usize = 0;
    while (i < segs) : (i += 1) {
        const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segs));
        const p = Pt{ .x = cx + r * @cos(a), .y = cy + r * @sin(a) };
        if (i == 0) appendOp(ops, n, .{ .mov = p }) else appendOp(ops, n, .{ .lin = p });
    }
    appendOp(ops, n, .close);
}

fn buildRect(ops: *[MAX_OPS]Op, n: *usize, x: f64, y: f64, w: f64, h: f64) void {
    appendOp(ops, n, .{ .mov = .{ .x = x, .y = y } });
    appendOp(ops, n, .{ .lin = .{ .x = x + w, .y = y } });
    appendOp(ops, n, .{ .lin = .{ .x = x + w, .y = y + h } });
    appendOp(ops, n, .{ .lin = .{ .x = x, .y = y + h } });
    appendOp(ops, n, .close);
}

fn appendOp(ops: *[MAX_OPS]Op, n: *usize, op: Op) void {
    if (n.* < MAX_OPS) {
        ops[n.*] = op;
        n.* += 1;
    }
}

fn viewBox(svg: []const u8) [4]f64 {
    const v = attr(svg, "viewBox") orelse return .{ 0, 0, 24, 24 };
    var it = std.mem.tokenizeAny(u8, v, " \t\n\r,");
    var out = [4]f64{ 0, 0, 24, 24 };
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const tok = it.next() orelse break;
        out[i] = std.fmt.parseFloat(f64, tok) catch 0;
    }
    return out;
}

fn num(v: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, v) catch null;
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < tag.len) {
        while (i < tag.len and isSpace(tag[i])) i += 1;
        if (i >= tag.len or tag[i] == '/' or tag[i] == '>') break;
        const name_start = i;
        while (i < tag.len and tag[i] != '=' and !isSpace(tag[i]) and tag[i] != '/' and tag[i] != '>') i += 1;
        const aname = tag[name_start..i];
        while (i < tag.len and isSpace(tag[i])) i += 1;
        if (i < tag.len and tag[i] == '=') {
            i += 1;
            while (i < tag.len and isSpace(tag[i])) i += 1;
            var val: []const u8 = &.{};
            if (i < tag.len and tag[i] == '"') {
                i += 1;
                const val_start = i;
                while (i < tag.len and tag[i] != '"') i += 1;
                val = tag[val_start..i];
                if (i < tag.len) i += 1;
            } else {
                const val_start = i;
                while (i < tag.len and !isSpace(tag[i]) and tag[i] != '"' and tag[i] != '/' and tag[i] != '>') i += 1;
                val = tag[val_start..i];
            }
            if (std.mem.eql(u8, aname, name)) return val;
        }
    }
    return null;
}

// ---- `d` attribute parser ----
const Scanner = struct {
    s: []const u8,
    i: usize = 0,

    fn skipWs(self: *Scanner) void {
        while (self.i < self.s.len and (self.s[self.i] == ' ' or self.s[self.i] == ',' or self.s[self.i] == '\t' or self.s[self.i] == '\n' or self.s[self.i] == '\r')) self.i += 1;
    }
    fn isSign(ch: u8) bool { return ch == '-' or ch == '+'; }
    fn isDigit(ch: u8) bool { return ch >= '0' and ch <= '9'; }
    fn isNumStart(ch: u8) bool { return isDigit(ch) or ch == '.' or isSign(ch); }

    fn number(self: *Scanner) ?f64 {
        self.skipWs();
        const s = self.s;
        var i = self.i;
        var neg = false;
        if (i < s.len and isSign(s[i])) {
            neg = s[i] == '-';
            i += 1;
        }
        const start = i;
        var any = false;
        while (i < s.len and isDigit(s[i])) : (i += 1) any = true;
        if (i < s.len and s[i] == '.') {
            i += 1;
            while (i < s.len and isDigit(s[i])) : (i += 1) any = true;
        }
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            var j = i + 1;
            if (j < s.len and isSign(s[j])) j += 1;
            const k0 = j;
            while (j < s.len and isDigit(s[j])) j += 1;
            if (j > k0) i = j;
        }
        if (!any) return null;
        const tok = s[start..i];
        self.i = i;
        const v = std.fmt.parseFloat(f64, tok) catch return null;
        return if (neg) -v else v;
    }

    fn flag(self: *Scanner) ?bool {
        self.skipWs();
        if (self.i < self.s.len and self.s[self.i] == '1') {
            self.i += 1;
            return true;
        }
        if (self.i < self.s.len and self.s[self.i] == '0') {
            self.i += 1;
            return false;
        }
        return null;
    }

    fn point(self: *Scanner) ?Pt {
        const x = self.number() orelse return null;
        const y = self.number() orelse return null;
        return .{ .x = x, .y = y };
    }
};

fn isCmd(ch: u8) bool {
    return switch (ch) {
        'M', 'm', 'L', 'l', 'H', 'h', 'V', 'v', 'A', 'a', 'C', 'c', 'Z', 'z' => true,
        else => false,
    };
}

fn angleOf(ux: f64, uy: f64, vx: f64, vy: f64) f64 {
    const dot = ux * vx + uy * vy;
    const cross = ux * vy - uy * vx;
    return std.math.atan2(cross, dot);
}

fn tessellateArc(ops: *[MAX_OPS]Op, n: *usize, x1: f64, y1: f64, x2: f64, y2: f64, rx: f64, ry: f64, large: bool, sweep: bool) void {
    if (rx == 0 or ry == 0) {
        appendOp(ops, n, .{ .lin = .{ .x = x2, .y = y2 } });
        return;
    }
    var rxx = @abs(rx);
    var ryy = @abs(ry);
    const x1p = (x1 - x2) / 2.0;
    const y1p = (y1 - y2) / 2.0;
    const lam = (x1p * x1p) / (rxx * rxx) + (y1p * y1p) / (ryy * ryy);
    if (lam > 1.0) {
        const s = @sqrt(lam);
        rxx *= s;
        ryy *= s;
    }
    const sgn: f64 = if (large != sweep) 1.0 else -1.0;
    const numer = rxx * rxx * ryy * ryy - rxx * rxx * y1p * y1p - ryy * ryy * x1p * x1p;
    const den = rxx * rxx * y1p * y1p + ryy * ryy * x1p * x1p;
    const coef = sgn * @sqrt(@max(0.0, numer / den));
    const cxp = coef * (rxx * y1p / ryy);
    const cyp = coef * (-(ryy * x1p / rxx));
    const cx = cxp + (x1 + x2) / 2.0;
    const cy = cyp + (y1 + y2) / 2.0;

    const theta1 = angleOf(1.0, 0.0, (x1p - cxp) / rxx, (y1p - cyp) / ryy);
    var dtheta = angleOf((x1p - cxp) / rxx, (y1p - cyp) / ryy, (-x1p - cxp) / rxx, (-y1p - cyp) / ryy);
    if (!sweep and dtheta > 0) dtheta -= 2.0 * std.math.pi;
    if (sweep and dtheta < 0) dtheta += 2.0 * std.math.pi;

    const steps: usize = @intCast(@max(2, @as(i32, @intFromFloat(@ceil(@abs(dtheta) / 0.35)))));
    var k: usize = 1;
    while (k <= steps) : (k += 1) {
        const t = theta1 + dtheta * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(steps));
        appendOp(ops, n, .{ .lin = .{ .x = cx + rxx * @cos(t), .y = cy + ryy * @sin(t) } });
    }
    appendOp(ops, n, .{ .lin = .{ .x = x2, .y = y2 } });
}

fn tessellateBezier(ops: *[MAX_OPS]Op, n: *usize, x0: f64, y0: f64, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) void {
    const steps: usize = 16;
    var k: usize = 1;
    while (k <= steps) : (k += 1) {
        const t = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(steps));
        const mt = 1.0 - t;
        const a = mt * mt * mt;
        const bb = 3.0 * mt * mt * t;
        const cc = 3.0 * mt * t * t;
        const dd = t * t * t;
        appendOp(ops, n, .{ .lin = .{ .x = a * x0 + bb * x1 + cc * x2 + dd * x3, .y = a * y0 + bb * y1 + cc * y2 + dd * y3 } });
    }
}

fn parseD(d: []const u8, ops: *[MAX_OPS]Op, n: *usize) void {
    var sc = Scanner{ .s = d };
    var cmd: u8 = 0;
    var cx: f64 = 0;
    var cy: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;

    while (true) {
        sc.skipWs();
        if (sc.i >= sc.s.len) break;
        const ch = sc.s[sc.i];
        if (isCmd(ch)) {
            cmd = ch;
            sc.i += 1;
        }

        switch (cmd) {
            'M', 'm' => {
                const abs = cmd == 'M';
                const p = sc.point() orelse break;
                const nx = if (abs) p.x else cx + p.x;
                const ny = if (abs) p.y else cy + p.y;
                appendOp(ops, n, .{ .mov = .{ .x = nx, .y = ny } });
                cx = nx;
                cy = ny;
                sx = nx;
                sy = ny;
                // implicit subsequent pairs are lines
                while (true) {
                    const save = sc.i;
                    sc.skipWs();
                    if (sc.i >= sc.s.len or !Scanner.isNumStart(sc.s[sc.i])) {
                        sc.i = save;
                        break;
                    }
                    const q = sc.point() orelse {
                        sc.i = save;
                        break;
                    };
                    const qx = if (abs) q.x else cx + q.x;
                    const qy = if (abs) q.y else cy + q.y;
                    appendOp(ops, n, .{ .lin = .{ .x = qx, .y = qy } });
                    cx = qx;
                    cy = qy;
                }
            },
            'L', 'l' => {
                const abs = cmd == 'L';
                while (true) {
                    const save = sc.i;
                    sc.skipWs();
                    if (sc.i >= sc.s.len or !Scanner.isNumStart(sc.s[sc.i])) {
                        sc.i = save;
                        break;
                    }
                    const q = sc.point() orelse {
                        sc.i = save;
                        break;
                    };
                    const qx = if (abs) q.x else cx + q.x;
                    const qy = if (abs) q.y else cy + q.y;
                    appendOp(ops, n, .{ .lin = .{ .x = qx, .y = qy } });
                    cx = qx;
                    cy = qy;
                }
            },
            'H', 'h' => {
                const abs = cmd == 'H';
                if (sc.number()) |v| {
                    const nx = if (abs) v else cx + v;
                    appendOp(ops, n, .{ .lin = .{ .x = nx, .y = cy } });
                    cx = nx;
                } else break;
            },
            'V', 'v' => {
                const abs = cmd == 'V';
                if (sc.number()) |v| {
                    const ny = if (abs) v else cy + v;
                    appendOp(ops, n, .{ .lin = .{ .x = cx, .y = ny } });
                    cy = ny;
                } else break;
            },
            'A', 'a' => {
                const abs = cmd == 'A';
                const rxx = sc.number() orelse break;
                const ryy = sc.number() orelse break;
                _ = sc.number() orelse break; // rotation (unused, 0 in our icons)
                const large = sc.flag() orelse break;
                const sweep = sc.flag() orelse break;
                const ex = sc.number() orelse break;
                const ey = sc.number() orelse break;
                const endx = if (abs) ex else cx + ex;
                const endy = if (abs) ey else cy + ey;
                tessellateArc(ops, n, cx, cy, endx, endy, rxx, ryy, large, sweep);
                cx = endx;
                cy = endy;
            },
            'C', 'c' => {
                const abs = cmd == 'C';
                while (true) {
                    const save = sc.i;
                    sc.skipWs();
                    if (sc.i >= sc.s.len or !Scanner.isNumStart(sc.s[sc.i])) {
                        sc.i = save;
                        break;
                    }
                    const p1 = sc.point() orelse {
                        sc.i = save;
                        break;
                    };
                    const p2 = sc.point() orelse {
                        sc.i = save;
                        break;
                    };
                    const p3 = sc.point() orelse {
                        sc.i = save;
                        break;
                    };
                    const x1 = if (abs) p1.x else cx + p1.x;
                    const y1 = if (abs) p1.y else cy + p1.y;
                    const x2 = if (abs) p2.x else cx + p2.x;
                    const y2 = if (abs) p2.y else cy + p2.y;
                    const x3 = if (abs) p3.x else cx + p3.x;
                    const y3 = if (abs) p3.y else cy + p3.y;
                    tessellateBezier(ops, n, cx, cy, x1, y1, x2, y2, x3, y3);
                    cx = x3;
                    cy = y3;
                }
            },
            'Z', 'z' => {
                appendOp(ops, n, .close);
                cx = sx;
                cy = sy;
            },
            else => break,
        }
    }
}

// ---- Tests ----
const testing = std.testing;

test "svg path parse basic commands" {
    var ops: [MAX_OPS]Op = undefined;
    var n: usize = 0;
    parseD("M13 5h6v6", &ops, &n);

    try testing.expectEqual(@as(usize, 3), n);
    try testing.expect(std.meta.activeTag(ops[0]) == .mov);
    try testing.expectApproxEqRel(@as(f64, 13), ops[0].mov.x, 1e-9);
    try testing.expectApproxEqRel(@as(f64, 5), ops[0].mov.y, 1e-9);
    // h6 -> (19,5), v6 -> (19,11)
    try testing.expectApproxEqRel(@as(f64, 19), ops[1].lin.x, 1e-9);
    try testing.expectApproxEqRel(@as(f64, 19), ops[2].lin.x, 1e-9);
    try testing.expectApproxEqRel(@as(f64, 11), ops[2].lin.y, 1e-9);
}

test "svg arc reaches endpoint" {
    var ops: [MAX_OPS]Op = undefined;
    var n: usize = 0;
    parseD("M3 12a9 9 0 1 0 9-9", &ops, &n);

    try testing.expect(n > 3);
    const last = ops[n - 1];
    try testing.expectApproxEqAbs(@as(f64, 12), last.lin.x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 3), last.lin.y, 0.05);
}

test "svg render rasterizes stroke inherited from root" {
    const w: i32 = 40;
    const h: i32 = 40;
    const stride = w * 4;
    const data = try std.testing.allocator.alloc(u8, @intCast(stride * h));
    defer std.testing.allocator.free(data);
    @memset(data, 0); // transparent ARGB32

    const surf = c.cairo_image_surface_create_for_data(data.ptr, c.CAIRO_FORMAT_ARGB32, w, h, stride);
    defer _ = c.cairo_surface_destroy(surf);
    const cr = c.cairo_create(surf);
    defer c.cairo_destroy(cr);

    // Root <svg> carries the stroke; the <path> only has a `d`.
    render(cr, "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\"><path d=\"M22 2 2 22\"/></svg>", 0, 0, 40, .{ .r = 1, .g = 0, .b = 0 });
    _ = c.cairo_surface_flush(surf);

    // Slash passes through the box center (20,20) after centering the 24 box.
    const i: usize = 20 * stride + 20 * 4;
    // ARGB32 (little-endian) = B,G,R,A; a red stroke is strong in R and weak in B.
    try std.testing.expect(data[i + 2] > 200);
    try std.testing.expect(data[i + 0] < 80);
}

test "svg render fills hardcoded black paths" {
    const w: i32 = 24;
    const h: i32 = 24;
    const stride = w * 4;
    const data = try std.testing.allocator.alloc(u8, @intCast(stride * h));
    defer std.testing.allocator.free(data);
    @memset(data, 0);

    const surf = c.cairo_image_surface_create_for_data(data.ptr, c.CAIRO_FORMAT_ARGB32, w, h, stride);
    defer _ = c.cairo_surface_destroy(surf);
    const cr = c.cairo_create(surf);
    defer c.cairo_destroy(cr);

    render(cr, "<svg viewBox=\"0 0 24 24\" fill=\"none\"><rect x=\"4\" y=\"4\" width=\"10\" height=\"10\" fill=\"#000000\"/></svg>", 0, 0, 24, .{ .r = 0, .g = 0, .b = 0 });
    _ = c.cairo_surface_flush(surf);

    const i: usize = 8 * stride + 8 * 4;
    try std.testing.expect(data[i + 3] > 200); // opaque
    try std.testing.expect(data[i + 2] < 20); // black (R channel near 0)
}

test "viewBox parses through xml declaration and comment" {
    const svg = "<?xml version=\"1.0\" encoding=\"utf-8\"?><!-- note -->\n<svg width=\"800px\" height=\"800px\" viewBox=\"0 0 48 48\" fill=\"none\"><rect width=\"48\" height=\"48\" fill=\"white\"/></svg>";
    const vb = viewBox(rootTag(svg));
    try testing.expectEqual(@as(f64, 0), vb[0]);
    try testing.expectEqual(@as(f64, 0), vb[1]);
    try testing.expectEqual(@as(f64, 48), vb[2]);
    try testing.expectEqual(@as(f64, 48), vb[3]);
}

test "svg path parses cubic bezier to endpoint" {
    var ops: [MAX_OPS]Op = undefined;
    var n: usize = 0;
    parseD("M4 16c-1.1 0-2-.9-2-2", &ops, &n);

    try testing.expect(n > 3);
    const last = ops[n - 1];
    // End of the curve: P3 = (4-2, 16-2) = (2,14).
    try testing.expectApproxEqAbs(@as(f64, 2), last.lin.x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 14), last.lin.y, 0.01);
}
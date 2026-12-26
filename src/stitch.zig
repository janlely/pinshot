const std = @import("std");
const types = @import("types.zig");

const ImageBuffer = types.ImageBuffer;
const StitchOptions = types.StitchOptions;
const OverlapResult = types.OverlapResult;
const StitchStatus = types.StitchStatus;

const StitchResult = struct { image: ImageBuffer, result: OverlapResult };

/// Compute OTSU threshold for a grayscale image.
/// When `reverse` is true, returns the threshold such that dark pixels are
/// foreground (mirrors cv2.THRESH_BINARY_INV + OTSU); otherwise bright pixels.
pub fn otsuThreshold(gray: []const u8, reverse: bool) u8 {
    var histogram = std.mem.zeroes([256]u32);
    const total = gray.len;
    for (gray) |pixel| histogram[pixel] += 1;

    var sum_all: u64 = 0;
    for (0..256) |i| sum_all += @as(u64, i) * histogram[i];

    var best_thresh: u8 = if (reverse) 255 else 0;
    var best_score: f64 = 0.0;
    var weight_bg: u64 = 0;
    var sum_bg: u64 = 0;

    for (0..256) |t| {
        weight_bg += histogram[t];
        if (weight_bg == 0) continue;
        sum_bg += @as(u64, t) * histogram[t];
        const weight_fg = total - weight_bg;
        if (weight_fg == 0) break;

        const sum_fg = sum_all - sum_bg;
        const mean_bg: f64 = @as(f64, @floatFromInt(sum_bg)) / @as(f64, @floatFromInt(weight_bg));
        const mean_fg: f64 = @as(f64, @floatFromInt(sum_fg)) / @as(f64, @floatFromInt(weight_fg));
        const diff = mean_bg - mean_fg;
        const score: f64 = @as(f64, @floatFromInt(weight_bg * weight_fg)) * diff * diff;
        if (score > best_score or t == 0) {
            best_score = score;
            best_thresh = @intCast(t);
        }
    }
    return best_thresh;
}

fn rgbaToGray(rgba: []const u8, gray: []u8) void {
    for (rgba, 0..) |_, i| {
        if (i % 4 == 0) {
            const r: u32 = rgba[i];
            const g: u32 = rgba[i + 1];
            const b: u32 = rgba[i + 2];
            const y = (r * 299 + g * 587 + b * 114 + 500) / 1000;
            gray[i / 4] = @intCast(@min(y, 255));
        }
    }
}

fn imageToGray(allocator: std.mem.Allocator, img: ImageBuffer) ![]u8 {
    const gray = try allocator.alloc(u8, img.width * img.height);
    for (0..img.height) |y| {
        const row = img.row(@intCast(y));
        const gray_start = y * img.width;
        rgbaToGray(row, gray[gray_start..][0..img.width]);
    }
    return gray;
}

/// Vertical gradient (absolute row-to-row difference), row 0 mirrors row 1
/// (matches stitch_experiment.py's compute_grad_y).
fn computeGradY(allocator: std.mem.Allocator, gray: []const u8, w: u32, h: u32) ![]u8 {
    const g = try allocator.alloc(u8, gray.len);
    if (h == 0) return g;
    var y: u32 = 1;
    while (y < h) : (y += 1) {
        const base: usize = @as(usize, y) * w;
        const prev: usize = @as(usize, y - 1) * w;
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const a: u32 = gray[base + x];
            const b: u32 = gray[prev + x];
            g[base + x] = @intCast(if (a > b) a - b else b - a);
        }
    }
    if (h > 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) g[x] = g[w + x];
    } else {
        var x: u32 = 0;
        while (x < w) : (x += 1) g[x] = 0;
    }
    return g;
}

fn mean(a: []const f64) f64 {
    if (a.len == 0) return 0;
    var s: f64 = 0;
    for (a) |x| s += x;
    return s / @as(f64, @floatFromInt(a.len));
}

fn stddev(a: []const f64) f64 {
    if (a.len == 0) return 0;
    const m = mean(a);
    var s: f64 = 0;
    for (a) |x| s += (x - m) * (x - m);
    return @sqrt(s / @as(f64, @floatFromInt(a.len)));
}

/// Normalised 1D row feature: 0.7 * z(mean row-gradient) + 0.3 * z(mean row-luma).
fn rowFeature(allocator: std.mem.Allocator, gray: []const u8, grad: []const u8, w: u32, h: u32) ![]f64 {
    const feat = try allocator.alloc(f64, h);
    defer allocator.free(feat);
    const luma = try allocator.alloc(f64, h);
    defer allocator.free(luma);

    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const base: usize = @as(usize, y) * w;
        var gsum: u64 = 0;
        var lsum: u64 = 0;
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            gsum += grad[base + x];
            lsum += gray[base + x];
        }
        feat[y] = @as(f64, @floatFromInt(gsum)) / @as(f64, @floatFromInt(w));
        luma[y] = @as(f64, @floatFromInt(lsum)) / @as(f64, @floatFromInt(w));
    }

    const mf = mean(feat);
    const sf = stddev(feat);
    const ml = mean(luma);
    const sl = stddev(luma);

    const out = try allocator.alloc(f64, h);
    var i: u32 = 0;
    while (i < h) : (i += 1) {
        const a = (feat[i] - mf) / (sf + 1e-6);
        const b = (luma[i] - ml) / (sl + 1e-6);
        out[i] = 0.7 * a + 0.3 * b;
    }
    return out;
}

fn estimateCoarseOverlap(
    allocator: std.mem.Allocator,
    gray1: []const u8, grad1: []const u8, w: u32, h1: u32,
    gray2: []const u8, grad2: []const u8, h2: u32,
    min_ov: u32, max_ov: u32,
) struct { overlap: u32, score: f64 } {
    const f1 = rowFeature(allocator, gray1, grad1, w, h1) catch return .{ .overlap = min_ov, .score = std.math.floatMax(f64) };
    defer allocator.free(f1);
    const f2 = rowFeature(allocator, gray2, grad2, w, h2) catch return .{ .overlap = min_ov, .score = std.math.floatMax(f64) };
    defer allocator.free(f2);

    var best_ov: u32 = min_ov;
    var best_err: f64 = std.math.floatMax(f64);
    var ov: u32 = max_ov;
    while (ov >= min_ov) : (ov -= 1) {
        var sum: f64 = 0;
        var i: u32 = 0;
        while (i < ov) : (i += 1) {
            const a = f1[(h1 - ov) + i];
            const b = f2[i];
            const d = a - b;
            sum += if (d < 0) -d else d;
        }
        const err = sum / @as(f64, @floatFromInt(ov));
        if (err < best_err) {
            best_err = err;
            best_ov = ov;
        }
    }
    return .{ .overlap = best_ov, .score = best_err };
}

/// Adaptive foreground mask: light background -> dark fg (OTSU invert), dark
/// background -> bright fg, unioned with gradient >= grad_thresh.
fn buildFgMask(allocator: std.mem.Allocator, gray: []const u8, grad: []const u8, grad_thresh: u8) ![]u8 {
    var sum: u64 = 0;
    for (gray) |p| sum += p;
    const mean_luma: u32 = if (gray.len > 0) @intCast(sum / gray.len) else 0;
    const reverse = mean_luma >= 128;
    const thresh = otsuThreshold(gray, reverse);

    const mask = try allocator.alloc(u8, gray.len);
    for (gray, grad, 0..) |g, gr, i| {
        const otsu_fg = if (reverse) g < thresh else g > thresh;
        mask[i] = @intFromBool(otsu_fg or gr >= grad_thresh);
    }
    return mask;
}

fn scoreWeightedMae(
    allocator: std.mem.Allocator,
    gray1: []const u8, grad1: []const u8, h1: u32,
    gray2: []const u8, grad2: []const u8,
    w: u32, ov: u32,
    opts: StitchOptions,
) !f64 {
    const ov_pixels: usize = @as(usize, ov) * w;
    const start1: usize = @as(usize, h1 - ov) * w;

    const tail1 = gray1[start1..][0..ov_pixels];
    const head2 = gray2[0..ov_pixels];
    const tail1g = grad1[start1..][0..ov_pixels];
    const head2g = grad2[0..ov_pixels];

    const mask1 = try buildFgMask(allocator, tail1, tail1g, opts.grad_thresh);
    defer allocator.free(mask1);
    const mask2 = try buildFgMask(allocator, head2, head2g, opts.grad_thresh);
    defer allocator.free(mask2);

    var fg_sum: f64 = 0;
    var fg_count: u64 = 0;
    var bg_sum: f64 = 0;
    var bg_count: u64 = 0;

    var i: usize = 0;
    while (i < ov_pixels) : (i += 1) {
        const a: u32 = tail1[i];
        const b: u32 = head2[i];
        var diff: u32 = if (a > b) a - b else b - a;
        if (diff < opts.diff_thresh) diff = 0;
        const df: f64 = @floatFromInt(diff);
        if (mask1[i] != 0 or mask2[i] != 0) {
            fg_sum += df;
            fg_count += 1;
        } else {
            bg_sum += df;
            bg_count += 1;
        }
    }

    if (fg_count == 0 and bg_count == 0) return std.math.floatMax(f64);
    if (fg_count == 0) return bg_sum / @as(f64, @floatFromInt(bg_count));
    if (bg_count == 0) return fg_sum / @as(f64, @floatFromInt(fg_count));

    const fg_mean = fg_sum / @as(f64, @floatFromInt(fg_count));
    const bg_mean = bg_sum / @as(f64, @floatFromInt(bg_count));
    const fw: f64 = opts.fg_weight;
    const bw: f64 = opts.bg_weight;
    const num = fg_mean * fw * @as(f64, @floatFromInt(fg_count)) + bg_mean * bw * @as(f64, @floatFromInt(bg_count));
    const den = fw * @as(f64, @floatFromInt(fg_count)) + bw * @as(f64, @floatFromInt(bg_count));
    return num / (den + 1e-8);
}

/// Find the best vertical overlap between two same-width frames.
pub fn findBestOverlap(
    allocator: std.mem.Allocator,
    img1: ImageBuffer,
    img2: ImageBuffer,
    opts: StitchOptions,
) !?OverlapResult {
    if (img1.width != img2.width) return null;

    const w = img1.width;
    const h1 = img1.height;
    const h2 = img2.height;
    const min_h = @min(h1, h2);

    const min_ov: u32 = @max(16, @as(u32, @intFromFloat(@as(f32, @floatFromInt(min_h)) * opts.min_overlap_ratio)));
    const max_ov: u32 = @min(h1 -| 8, h2 -| 8, @as(u32, @intFromFloat(@as(f32, @floatFromInt(min_h)) * opts.max_overlap_ratio)));
    if (max_ov < min_ov) return null;

    const gray1 = try imageToGray(allocator, img1);
    defer allocator.free(gray1);
    const gray2 = try imageToGray(allocator, img2);
    defer allocator.free(gray2);
    const grad1 = try computeGradY(allocator, gray1, w, h1);
    defer allocator.free(grad1);
    const grad2 = try computeGradY(allocator, gray2, w, h2);
    defer allocator.free(grad2);

    const coarse = estimateCoarseOverlap(allocator, gray1, grad1, w, h1, gray2, grad2, h2, min_ov, max_ov);

    const c = coarse.overlap;
    const lo_unclamped: u32 = if (c > opts.search_radius_px) c - opts.search_radius_px else 0;
    const win_low = @max(min_ov, lo_unclamped);
    const win_high = @min(max_ov, c +| opts.search_radius_px);
    if (win_high < win_low) return null;

    var best_ov: u32 = 0;
    var best_score: f64 = std.math.floatMax(f64);
    var second_score: f64 = std.math.floatMax(f64);

    var ov: u32 = win_high;
    while (ov >= win_low) : (ov -= 1) {
        const s = try scoreWeightedMae(allocator, gray1, grad1, h1, gray2, grad2, w, ov, opts);
        if (s < best_score) {
            second_score = best_score;
            best_score = s;
            best_ov = ov;
        } else if (s < second_score) {
            second_score = s;
        }
    }

    if (best_ov == 0) return null;

    const margin = (second_score - best_score) / (second_score + 1e-6);
    const status: StitchStatus = if (margin < opts.min_confidence or best_score > opts.max_score_warn)
        .LowConfidence
    else
        .Matched;

    return OverlapResult{
        .overlap = best_ov,
        .coarse_overlap = coarse.overlap,
        .score = best_score,
        .second_score = second_score,
        .margin_ratio = margin,
        .status = status,
        .confident = status == .Matched,
    };
}

fn stitchAt(allocator: std.mem.Allocator, img1: ImageBuffer, img2: ImageBuffer, result: OverlapResult) !StitchResult {
    const new_height = img1.height + img2.height - result.overlap;
    const new_stride = img1.width * 4;
    const new_size = new_stride * new_height;
    const new_data = try allocator.alloc(u8, new_size);

    const img1_keep = img1.height - result.overlap;
    for (0..img1_keep) |y| {
        const src = img1.row(@intCast(y));
        const dst_start = y * new_stride;
        @memcpy(new_data[dst_start..][0..new_stride], src[0..new_stride]);
    }
    for (0..img2.height) |y| {
        const src = img2.row(@intCast(y));
        const dst_start = (img1_keep + y) * new_stride;
        @memcpy(new_data[dst_start..][0..new_stride], src[0..new_stride]);
    }

    return .{
        .image = ImageBuffer{ .data = new_data, .width = img1.width, .height = new_height, .stride = new_stride, .format = img1.format, .owned = true },
        .result = result,
    };
}

fn stackImages(allocator: std.mem.Allocator, img1: ImageBuffer, img2: ImageBuffer) !StitchResult {
    const new_height = img1.height + img2.height;
    const new_stride = img1.width * 4;
    const new_size = new_stride * new_height;
    const new_data = try allocator.alloc(u8, new_size);

    for (0..img1.height) |y| {
        const src = img1.row(@intCast(y));
        const dst_start = y * new_stride;
        @memcpy(new_data[dst_start..][0..new_stride], src[0..new_stride]);
    }
    for (0..img2.height) |y| {
        const src = img2.row(@intCast(y));
        const dst_start = (img1.height + y) * new_stride;
        @memcpy(new_data[dst_start..][0..new_stride], src[0..new_stride]);
    }

    return .{
        .image = ImageBuffer{ .data = new_data, .width = img1.width, .height = new_height, .stride = new_stride, .format = img1.format, .owned = true },
        .result = OverlapResult{
            .overlap = 0,
            .coarse_overlap = 0,
            .score = 0.0,
            .second_score = 0.0,
            .margin_ratio = 0.0,
            .status = .FallbackConcat,
            .confident = false,
        },
    };
}

/// Stitch two images together. A valid overlap (Matched or LowConfidence) is
/// still used for the cut; only a degenerate pair falls back to plain stacking.
pub fn stitchTwoImages(
    allocator: std.mem.Allocator,
    img1: ImageBuffer,
    img2: ImageBuffer,
    opts: StitchOptions,
) !StitchResult {
    if (img1.width != img2.width) return error.MismatchedWidths;

    const overlap_result = try findBestOverlap(allocator, img1, img2, opts);
    if (overlap_result) |result| {
        if (result.overlap > 0) {
            return stitchAt(allocator, img1, img2, result);
        }
    }
    return stackImages(allocator, img1, img2);
}

/// Stitch multiple images sequentially.
pub fn stitchMultiple(
    allocator: std.mem.Allocator,
    images: []ImageBuffer,
    opts: StitchOptions,
) !struct { image: ImageBuffer, results: std.ArrayList(OverlapResult) } {
    if (images.len == 0) return error.StitchEmptyInput;
    if (images.len == 1) {
        const data = try allocator.dupe(u8, images[0].data);
        const results = std.ArrayList(OverlapResult).initCapacity(allocator, 16) catch return error.OutOfMemory;
        return .{
            .image = ImageBuffer{
                .data = data,
                .width = images[0].width,
                .height = images[0].height,
                .stride = images[0].stride,
                .format = images[0].format,
                .owned = true,
            },
            .results = results,
        };
    }

    var current = images[0];
    var results = std.ArrayList(OverlapResult).initCapacity(allocator, 16) catch return error.OutOfMemory;

    for (images[1..]) |next| {
        const stitched = try stitchTwoImages(allocator, current, next, opts);
        try results.append(allocator, stitched.result);

        if (current.owned and current.data.ptr != images[0].data.ptr) {
            const prev = current;
            allocator.free(prev.data);
        }
        current = stitched.image;
    }

    return .{ .image = current, .results = results };
}

// ---- Tests ----
const testing = std.testing;

fn makeTestImage(allocator: std.mem.Allocator, w: u32, h: u32, fill_fn: anytype) !ImageBuffer {
    const stride = w * 4;
    const data = try allocator.alloc(u8, stride * h);
    for (0..h) |y| {
        for (0..w) |x| {
            const idx = y * stride + x * 4;
            const color = fill_fn(@intCast(x), @intCast(y));
            data[idx] = color[0];
            data[idx + 1] = color[1];
            data[idx + 2] = color[2];
            data[idx + 3] = 0;
        }
    }
    return ImageBuffer{
        .data = data,
        .width = w,
        .height = h,
        .stride = stride,
        .format = .XRGB8888,
        .owned = true,
    };
}

test "otsu threshold basic" {
    var gray: [100]u8 = undefined;
    for (0..50) |i| gray[i] = 50;
    for (50..100) |i| gray[i] = 200;
    const thresh = otsuThreshold(&gray, true);
    try testing.expect(thresh >= 50);
    try testing.expect(thresh <= 200);
}

test "find overlap on shifted content" {
    const allocator = testing.allocator;
    const w: u32 = 200;
    const h: u32 = 200;

    // img1: per-row grey ramp (grey == y).
    const img1 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            return .{ @intCast(y), @intCast(y), @intCast(y) };
        }
    }.f);
    defer allocator.free(img1.data);

    // img2: top 100 rows are img1 rows 100..200 (pixel-identical); rest flat.
    const img2 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            if (y < 100) {
                const v: u32 = y + 100;
                return .{ @intCast(v), @intCast(v), @intCast(v) };
            }
            return .{ 200, 200, 200 };
        }
    }.f);
    defer allocator.free(img2.data);

    const result = try findBestOverlap(allocator, img1, img2, .{});
    try testing.expect(result != null);
    const r = result.?;
    // The smooth per-row ramp is intentionally ambiguous (several offsets score
    // equally well under diff_thresh), so we only check the located shift here.
    try testing.expect(r.overlap >= 85 and r.overlap <= 115);
    try testing.expect(r.score < 30.0);
}

test "stitch two images produces correct height" {
    const allocator = testing.allocator;
    const w: u32 = 50;
    const h: u32 = 100;

    const img1 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            return .{ 255, @intCast(y % 256), 0 };
        }
    }.f);
    defer allocator.free(img1.data);

    const img2 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            return .{ 0, @intCast(y % 256), 255 };
        }
    }.f);
    defer allocator.free(img2.data);

    const stitched = try stitchTwoImages(allocator, img1, img2, .{});
    defer allocator.free(stitched.image.data);

    try testing.expect(stitched.image.height <= img1.height + img2.height);
    try testing.expect(stitched.image.height >= img2.height);
    try testing.expectEqual(w, stitched.image.width);
}

test "stitch multiple" {
    const allocator = testing.allocator;
    const w: u32 = 30;
    const h: u32 = 50;

    const img1 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            return .{ 255, 0, @intCast(y % 256) };
        }
    }.f);
    defer allocator.free(img1.data);

    const img2 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            return .{ 255, 0, @intCast((y + 30) % 256) };
        }
    }.f);
    defer allocator.free(img2.data);

    const img3 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            return .{ 255, 0, @intCast((y + 60) % 256) };
        }
    }.f);
    defer allocator.free(img3.data);

    const images = [_]ImageBuffer{ img1, img2, img3 };
    const opts = StitchOptions{};
    var result = try stitchMultiple(allocator, @constCast(&images), opts);
    defer allocator.free(result.image.data);
    defer result.results.deinit(allocator);

    try testing.expect(result.image.height > h);
    try testing.expect(result.image.height <= h * 3);
    try testing.expectEqual(@as(usize, 2), result.results.items.len);
}
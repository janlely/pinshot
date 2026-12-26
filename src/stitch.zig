const std = @import("std");
const types = @import("types.zig");

const ImageBuffer = types.ImageBuffer;
const StitchOptions = types.StitchOptions;
const OverlapResult = types.OverlapResult;

/// Compute OTSU threshold for a grayscale image.
/// When `reverse` is true, returns the threshold for inverted foreground (dark bg).
pub fn otsuThreshold(gray: []const u8, reverse: bool) u8 {
    var histogram = std.mem.zeroes([256]u32);
    const total = gray.len;

    for (gray) |pixel| {
        histogram[pixel] += 1;
    }

    var sum_all: u64 = 0;
    for (0..256) |i| {
        sum_all += @as(u64, i) * histogram[i];
    }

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

        const is_better = score > best_score;
        if (is_better or t == 0) {
            best_score = score;
            best_thresh = @intCast(t);
        }
    }

    return best_thresh;
}

/// Convert XRGB8888 row data to grayscale.
fn rgbaToGray(rgba: []const u8, gray: []u8) void {
    for (rgba, 0..) |_, i| {
        if (i % 4 == 0) {
            const r: u32 = rgba[i];
            const g: u32 = rgba[i + 1];
            const b: u32 = rgba[i + 2];
            // ITU-R BT.601 luminance
            const y = (r * 299 + g * 587 + b * 114 + 500) / 1000;
            gray[i / 4] = @intCast(@min(y, 255));
        }
    }
}

/// Create foreground mask from grayscale using OTSU threshold.
fn createFgMask(allocator: std.mem.Allocator, gray: []const u8, reverse: bool) ![]u8 {
    const thresh = otsuThreshold(gray, reverse);
    const mask = try allocator.alloc(u8, gray.len);
    for (gray, 0..) |pixel, i| {
        // reverse=true aligns with img_cat.py THRESH_BINARY_INV: dark pixels = foreground
        mask[i] = if (reverse) @intFromBool(pixel < thresh) else @intFromBool(pixel > thresh);
    }
    return mask;
}

/// Convert an entire ImageBuffer to grayscale.
fn imageToGray(allocator: std.mem.Allocator, img: ImageBuffer) ![]u8 {
    const gray = try allocator.alloc(u8, img.width * img.height);
    for (0..img.height) |y| {
        const row = img.row(@intCast(y));
        const gray_start = y * img.width;
        rgbaToGray(row, gray[gray_start..][0..img.width]);
    }
    return gray;
}

/// Box-average a grayscale image by `d`×`d` blocks. Only the first `h` rows are
/// considered (the rows actually used by the overlap search).
fn downsampleGray(
    allocator: std.mem.Allocator,
    gray: []const u8,
    w: u32,
    h: u32,
    d: u32,
) ![]u8 {
    const cw = w / d;
    const ch = h / d;
    const out = try allocator.alloc(u8, cw * ch);
    var cy: u32 = 0;
    while (cy < ch) : (cy += 1) {
        var cx: u32 = 0;
        while (cx < cw) : (cx += 1) {
            var sum: u32 = 0;
            var cnt: u32 = 0;
            var yy: u32 = cy * d;
            const yy_end = @min(cy * d + d, h);
            while (yy < yy_end) : (yy += 1) {
                var xx: u32 = cx * d;
                const xx_end = @min(cx * d + d, w);
                while (xx < xx_end) : (xx += 1) {
                    sum += gray[yy * w + xx];
                    cnt += 1;
                }
            }
            out[cy * cw + cx] = @intCast(@min(255, sum / cnt));
        }
    }
    return out;
}

const SearchResult = struct { overlap: u32, score: f64, confident: bool };

/// Run the overlap search over [max_overlap, min_overlap] (descending) on the
/// given (possibly downsampled) grayscale + mask planes.
fn searchRange(
    allocator: std.mem.Allocator,
    gray1: []const u8, mask1: []const u8, h1: u32,
    gray2: []const u8, mask2: []const u8, h2: u32,
    w: u32,
    max_overlap: u32,
    min_overlap: u32,
    opts: StitchOptions,
) !?SearchResult {
    var best_overlap: u32 = 0;
    var best_score: f64 = std.math.floatMax(f64);
    var scores = std.ArrayList(f64).initCapacity(allocator, 64) catch return error.OutOfMemory;
    defer scores.deinit(allocator);

    var candidate: u32 = max_overlap;
    while (candidate >= min_overlap) : (candidate -= 1) {
        const score = try computeWeightedMAE(gray1, mask1, h1, gray2, mask2, h2, w, candidate, opts);
        try scores.append(allocator, score);
        if (score < best_score) {
            best_score = score;
            best_overlap = candidate;
        }
    }
    if (best_overlap == 0) return null;

    var score_sum: f64 = 0;
    for (scores.items) |s| score_sum += s;
    const avg_score = score_sum / @as(f64, @floatFromInt(scores.items.len));
    return .{ .overlap = best_overlap, .score = best_score, .confident = best_score < avg_score * 0.7 };
}

/// Find the best overlap between two images using foreground-weighted MAE.
///
/// img1 is the top image, img2 is the bottom image.
/// Returns the overlap height and score, or null if no valid overlap.
///
/// This is coarse-to-fine: a cheap pass on 1/d-scaled planes locates the best
/// overlap, then a full-resolution pass refines it inside a small window, so the
/// cost is proportional to the window rather than the whole candidate range.
pub fn findBestOverlap(
    allocator: std.mem.Allocator,
    img1: ImageBuffer,
    img2: ImageBuffer,
    opts: StitchOptions,
) !?OverlapResult {
    if (img1.width != img2.width) {
        // Images must have same width to stitch
        return null;
    }

    const w = img1.width;
    const h1 = img1.height - opts.bottom_crop;
    const h2 = img2.height - opts.top_crop;

    const min_overlap: u32 = @intFromFloat(@as(f32, @floatFromInt(@min(h1, h2))) * opts.min_overlap_ratio);
    const max_overlap: u32 = @min(h1, h2) - 10;

    if (min_overlap > max_overlap or min_overlap == 0) {
        return null;
    }

    // Convert to grayscale + foreground masks (cheap relative to the search).
    const gray1 = try imageToGray(allocator, img1);
    defer allocator.free(gray1);
    const gray2 = try imageToGray(allocator, img2);
    defer allocator.free(gray2);

    const mask1 = try createFgMask(allocator, gray1, opts.otsu_reverse);
    defer allocator.free(mask1);
    const mask2 = try createFgMask(allocator, gray2, opts.otsu_reverse);
    defer allocator.free(mask2);

    const d: u32 = if (w >= 160) 4 else if (w >= 40) 2 else 1;

    if (d > 1) {
        const cw = w / d;
        const ch1 = h1 / d;
        const ch2 = h2 / d;
        const cmin: u32 = @max(1, min_overlap / d);
        const cmax: u32 = max_overlap / d;

        if (ch1 != 0 and ch2 != 0 and cmin <= cmax) {
            const cgray1 = try downsampleGray(allocator, gray1, w, h1, d);
            defer allocator.free(cgray1);
            const cgray2 = try downsampleGray(allocator, gray2, w, h2, d);
            defer allocator.free(cgray2);

            const cmask1 = try createFgMask(allocator, cgray1, opts.otsu_reverse);
            defer allocator.free(cmask1);
            const cmask2 = try createFgMask(allocator, cgray2, opts.otsu_reverse);
            defer allocator.free(cmask2);

            if (try searchRange(allocator, cgray1, cmask1, ch1, cgray2, cmask2, ch2, cw, cmax, cmin, opts)) |coarse| {
                const center = coarse.overlap * d;
                const window = d * 2;
                var lo: u32 = if (center >= window) center - window else 0;
                var hi: u32 = center + window;
                if (lo < min_overlap) lo = min_overlap;
                if (hi > max_overlap) hi = max_overlap;
                if (hi < lo) hi = lo;
                if (try searchRange(allocator, gray1, mask1, h1, gray2, mask2, h2, w, hi, lo, opts)) |fine| {
                    return OverlapResult{ .overlap = fine.overlap, .score = fine.score, .confident = coarse.confident };
                }
            }
        }
    }

    // Exhaustive fallback (also used when the images are too small to decimate).
    if (try searchRange(allocator, gray1, mask1, h1, gray2, mask2, h2, w, max_overlap, min_overlap, opts)) |r| {
        return OverlapResult{ .overlap = r.overlap, .score = r.score, .confident = r.confident };
    }
    return null;
}

/// Compute weighted MAE between bottom of img1 and top of img2 for a given overlap.
fn computeWeightedMAE(
    gray1: []const u8, mask1: []const u8, h1: u32,
    gray2: []const u8, mask2: []const u8, _: u32,
    w: u32, overlap: u32,
    opts: StitchOptions,
) !f64 {
    const bottom1_start = (h1 - overlap) * w;
    const top2_start: u32 = 0;

    var total_error: f64 = 0;
    var fg_count: u32 = 0;
    var bg_count: u32 = 0;
    var fg_error: f64 = 0;
    var bg_error: f64 = 0;

    for (0..overlap) |row| {
        const idx1 = bottom1_start + row * w;
        const idx2 = top2_start + row * w;
        for (0..w) |col| {
            const g1: u32 = gray1[idx1 + col];
            const g2: u32 = gray2[idx2 + col];
            const diff = if (g1 > g2) g1 - g2 else g2 - g1;

            const is_fg = mask1[idx1 + col] != 0 or mask2[idx2 + col] != 0;
            if (diff < opts.diff_thresh) continue;

            const diff_f: f64 = @floatFromInt(diff);
            if (is_fg) {
                fg_error += diff_f;
                fg_count += 1;
            } else {
                bg_error += diff_f;
                bg_count += 1;
            }
        }
    }

    // img_cat.py formula:
    //   weighted_diff = (mean_fg * fg_weight * len_fg + mean_bg * bg_weight * len_bg) / (len_fg + len_bg)
    // which equals (fg_error * fg_weight + bg_error * bg_weight) / total_count
    const total_count = fg_count + bg_count;
    if (total_count == 0) return 0.0;
    total_error = (fg_error * opts.fg_weight + bg_error * opts.bg_weight) / @as(f64, @floatFromInt(total_count));

    return total_error;
}

/// Stitch two images together using the best overlap found.
/// Returns the stitched image buffer.
pub fn stitchTwoImages(
    allocator: std.mem.Allocator,
    img1: ImageBuffer,
    img2: ImageBuffer,
    opts: StitchOptions,
) !struct { image: ImageBuffer, result: OverlapResult } {
    const overlap_result = try findBestOverlap(allocator, img1, img2, opts);

    if (overlap_result) |result| {
        // Stitch: top = img1[0..h1-overlap], then all of img2
        const new_height = img1.height + img2.height - result.overlap;
        const new_stride = img1.width * 4;
        const new_size = new_stride * new_height;
        const new_data = try allocator.alloc(u8, new_size);

        // Copy img1 up to overlap
        const img1_keep = img1.height - result.overlap;
        for (0..img1_keep) |y| {
            const src = img1.row(@intCast(y));
            const dst_start = y * new_stride;
            @memcpy(new_data[dst_start..][0..new_stride], src[0..new_stride]);
        }

        // Copy all of img2
        for (0..img2.height) |y| {
            const src = img2.row(@intCast(y));
            const dst_start = (img1_keep + y) * new_stride;
            @memcpy(new_data[dst_start..][0..new_stride], src[0..new_stride]);
        }

        const stitched = ImageBuffer{
            .data = new_data,
            .width = img1.width,
            .height = new_height,
            .stride = new_stride,
            .format = img1.format,
            .owned = true,
        };

        return .{ .image = stitched, .result = result };
    } else {
        // Fallback: simple vertical concatenation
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

        const stitched = ImageBuffer{
            .data = new_data,
            .width = img1.width,
            .height = new_height,
            .stride = new_stride,
            .format = img1.format,
            .owned = true,
        };

        const result = OverlapResult{
            .overlap = 0,
            .score = std.math.floatMax(f64),
            .confident = false,
        };

        return .{ .image = stitched, .result = result };
    }
}

/// Stitch multiple images sequentially.
pub fn stitchMultiple(
    allocator: std.mem.Allocator,
    images: []ImageBuffer,
    opts: StitchOptions,
) !struct { image: ImageBuffer, results: std.ArrayList(OverlapResult) } {
    if (images.len == 0) return error.StitchEmptyInput;
    if (images.len == 1) {
        // Clone the single image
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

        // Free intermediate results (but not the original images)
        if (current.owned and current.data.ptr != images[0].data.ptr) {
            // Free intermediate buffer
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
            data[idx] = color[0]; // R
            data[idx + 1] = color[1]; // G
            data[idx + 2] = color[2]; // B
            data[idx + 3] = 0; // X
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
    // Simple two-peak histogram
    var gray: [100]u8 = undefined;
    for (0..50) |i| gray[i] = 50;
    for (50..100) |i| gray[i] = 200;
    const thresh = otsuThreshold(&gray, true);
    // Threshold should be between the two values (50 and 200)
    try testing.expect(thresh >= 50);
    try testing.expect(thresh <= 200);
}

test "find overlap identical images" {
    const allocator = testing.allocator;
    const w: u32 = 100;
    const h: u32 = 200;

    // Create two images where the bottom 100px of img1 matches top 100px of img2
    const img1 = try makeTestImage(allocator, w, h, struct {
        fn f(x: u32, y: u32) [3]u8 {
            _ = x;
            return .{ @intCast(y % 256), @intCast(y % 256), 128 };
        }
    }.f);
    defer allocator.free(img1.data);

    const img2 = try makeTestImage(allocator, w, h, struct {
        fn f(x: u32, y: u32) [3]u8 {
            _ = x;
            return .{ @intCast(y % 256), @intCast((y + 100) % 256), 128 };
        }
    }.f);
    defer allocator.free(img2.data);

    const opts = StitchOptions{
        .min_overlap_ratio = 0.3,
        .diff_thresh = 5,
    };

    const result = try findBestOverlap(allocator, img1, img2, opts);
    if (result) |r| {
        // Overlap should be non-trivial for these similar images
        try testing.expect(r.overlap >= 50);
        try testing.expect(r.score < 20.0);
    } else {
        try testing.expect(false); // Should find overlap
    }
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

    const opts = StitchOptions{};
    const stitched = try stitchTwoImages(allocator, img1, img2, opts);
    defer allocator.free(stitched.image.data);

    // Height should be h1 + h2 - overlap (overlap should be non-zero for similar images)
    try testing.expect(stitched.image.height <= img1.height + img2.height);
    try testing.expect(stitched.image.height >= img2.height); // At least the height of img2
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
test "find overlap coarse-to-fine on a wide image" {
    const allocator = testing.allocator;
    const w: u32 = 400;
    const h: u32 = 200;

    // img1: per-row grey ramp (grey == y), so rows are unambiguous.
    const img1 = try makeTestImage(allocator, w, h, struct {
        fn f(_: u32, y: u32) [3]u8 {
            return .{ @intCast(y), @intCast(y), @intCast(y) };
        }
    }.f);
    defer allocator.free(img1.data);

    // img2: top 100 rows match img1 rows 100..200; the rest is a flat color.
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

    const opts = StitchOptions{ .min_overlap_ratio = 0.3 };
    const result = try findBestOverlap(allocator, img1, img2, opts);
    try testing.expect(result != null);
    const r = result.?;
    try testing.expect(r.overlap >= 85 and r.overlap <= 115);
    try testing.expect(r.score < 30.0);
}

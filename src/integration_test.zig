const std = @import("std");
const c = @import("c");
const types = @import("types.zig");
const png = @import("png.zig");
const stitch = @import("stitch.zig");
const util = @import("util.zig");

/// Generate an overlapping test frame. Each frame is a gradient that shifts
/// down by `shift` pixels per frame, creating a known overlap region.
fn makeFrame(allocator: std.mem.Allocator, w: u32, h: u32, offset: u32) !types.ImageBuffer {
    const stride = w * 4;
    const data = try allocator.alloc(u8, stride * h);
    for (0..h) |y| {
        for (0..w) |x| {
            const idx = y * stride + x * 4;
            const v = (y + offset) % 256;
            data[idx] = @intCast(x % 256); // R gradient (horizontal structure)
            data[idx + 1] = @intCast(v); // G gradient (vertical structure)
            data[idx + 2] = 128;
            data[idx + 3] = 0;
        }
    }
    return .{ .data = data, .width = w, .height = h, .stride = stride, .format = .XRGB8888, .owned = true };
}

fn writeFrameToFile(allocator: std.mem.Allocator, path: []const u8, img: types.ImageBuffer) !void {
    var buf = try util.PngBufferWriter.init(allocator, 65536);
    defer buf.deinit();
    try png.writePng(allocator, buf.writer(), img);
    try util.writeFile(path, buf.items());
}

test "full pipeline: generate -> encode -> decode -> stitch" {
    const allocator = std.testing.allocator;
    const w: u32 = 100;
    const h: u32 = 200;
    const shift: u32 = 100; // 100px overlap between consecutive frames

    // Generate 3 frames with known overlap
    var f0 = try makeFrame(allocator, w, h, 0);
    defer f0.deinit(allocator);
    var f1 = try makeFrame(allocator, w, h, shift);
    defer f1.deinit(allocator);
    var f2 = try makeFrame(allocator, w, h, 2 * shift);
    defer f2.deinit(allocator);

    // Write to files (validates PNG encoding)
    try writeFrameToFile(allocator, "/tmp/pinshot_frame_0.png", f0);
    try writeFrameToFile(allocator, "/tmp/pinshot_frame_1.png", f1);
    try writeFrameToFile(allocator, "/tmp/pinshot_frame_2.png", f2);

    // Read back (validates PNG decoding)
    var l0 = try png.loadPng(allocator, "/tmp/pinshot_frame_0.png");
    defer l0.deinit(allocator);
    var l1 = try png.loadPng(allocator, "/tmp/pinshot_frame_1.png");
    defer l1.deinit(allocator);
    var l2 = try png.loadPng(allocator, "/tmp/pinshot_frame_2.png");
    defer l2.deinit(allocator);

    try std.testing.expectEqual(w, l0.width);
    try std.testing.expectEqual(h, l0.height);
    try std.testing.expectEqual(w, l1.width);
    try std.testing.expectEqual(h, l2.height);

    // Stitch (validates the core stitching algorithm)
    const frames = [_]types.ImageBuffer{ l0, l1, l2 };
    var result = try stitch.stitchMultiple(allocator, @constCast(&frames), .{});
    defer result.image.deinit(allocator);
    defer result.results.deinit(allocator);

    try std.testing.expect(result.image.height <= h * 3);
    try std.testing.expect(result.image.height >= h);
    try std.testing.expectEqual(w, result.image.width);
    try std.testing.expectEqual(@as(usize, 2), result.results.items.len);

    // Save the stitched result so the user can inspect it
    try writeFrameToFile(allocator, "/tmp/pinshot_stitched.png", result.image);
}
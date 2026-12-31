//! Standalone ScreenCast + PipeWire frame-capture test.
//!
//! This binary isolates the GNOME capture pipeline from the pinshot GUI so we
//! can verify it independently:
//!   1. create a ScreenCast portal session and get the PipeWire node,
//!   2. connect a PipeWire capture stream and wait for real frames,
//!   3. crop a centered ROI,
//!   4. dump a PNG sequence to disk.
//!
//! Configuration via env vars:
//!   PINSHOT_TEST_DIR           output directory (default /tmp/pinshot-screencast)
//!   PINSHOT_TEST_COUNT         number of ROI frames (default 5)
//!   PINSHOT_TEST_INTERVAL_MS   delay between frames (default 300)
//!   PINSHOT_DEBUG_SCREENCAST   verbose PipeWire/portal logging (any value)

const std = @import("std");
const c = @import("c");
const types = @import("types.zig");
const png = @import("png.zig");
const util = @import("util.zig");
const screencast = @import("screencast.zig");

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    const dir = envStr("PINSHOT_TEST_DIR", "/tmp/pinshot-screencast");
    const count = envU32("PINSHOT_TEST_COUNT", 5);
    const interval_ms = envU32("PINSHOT_TEST_INTERVAL_MS", 300);

    std.debug.print("pinshot-screencast-test: out={s} frames={d} interval={d}ms\n", .{ dir, count, interval_ms });

    const dir_z = try allocator.allocSentinel(u8, dir.len, 0);
    defer allocator.free(dir_z);
    @memcpy(dir_z[0..dir.len], dir);
    _ = c.mkdir(@ptrCast(dir_z.ptr), 0o755);

    std.debug.print("starting ScreenCast portal + PipeWire session...\n", .{});
    try screencast.Screencast.start(allocator);
    defer screencast.Screencast.stop();

    var first = try screencast.Screencast.grab(allocator);
    defer first.deinit(allocator);
    std.debug.print("first frame: {d}x{d} stride={d}\n", .{ first.width, first.height, first.stride });

    const full_path = try std.fmt.allocPrint(allocator, "{s}/full.png", .{dir});
    defer allocator.free(full_path);
    try dumpPng(allocator, first, full_path);
    std.debug.print("wrote {s}\n", .{full_path});

    const roi = centeredRoi(first.width, first.height, 60);

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        sleepMs(interval_ms);

        var frame = try screencast.Screencast.grab(allocator);
        defer frame.deinit(allocator);

        var cropped = try frame.crop(allocator, roi.x, roi.y, roi.w, roi.h);
        defer cropped.deinit(allocator);

        const path = try std.fmt.allocPrint(allocator, "{s}/roi_{d:0>4}.png", .{ dir, i });
        defer allocator.free(path);
        try dumpPng(allocator, cropped, path);
        std.debug.print("wrote {s} ({d}x{d})\n", .{ path, cropped.width, cropped.height });
    }

    std.debug.print("done.\n", .{});
}

fn dumpPng(allocator: std.mem.Allocator, img: types.ImageBuffer, path: []const u8) !void {
    var buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
    defer buf.deinit();
    try png.writePng(allocator, buf.writer(), img);
    try util.writeFile(path, buf.items());
}

fn centeredRoi(width: u32, height: u32, pct: u32) struct { x: u32, y: u32, w: u32, h: u32 } {
    const w = @max(1, width * pct / 100);
    const h = @max(1, height * pct / 100);
    return .{ .x = (width - w) / 2, .y = (height - h) / 2, .w = w, .h = h };
}

fn sleepMs(ms: u32) void {
    _ = c.poll(null, 0, @intCast(ms));
}

fn envStr(name: [*:0]const u8, default: []const u8) []const u8 {
    const v = std.c.getenv(name) orelse return default;
    return std.mem.span(v);
}

fn envU32(name: [*:0]const u8, default: u32) u32 {
    const s = envStr(name, "");
    if (s.len == 0) return default;
    return std.fmt.parseInt(u32, s, 10) catch default;
}

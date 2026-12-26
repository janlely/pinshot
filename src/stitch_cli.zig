const std = @import("std");
const types = @import("types.zig");
const stitch = @import("stitch.zig");
const png = @import("png.zig");
const util = @import("util.zig");

const ImageBuffer = types.ImageBuffer;

fn statusName(s: types.StitchStatus) []const u8 {
    return switch (s) {
        .Matched => "Matched",
        .LowConfidence => "LowConfidence",
        .FallbackConcat => "FallbackConcat",
    };
}

/// Stitch a list of PNG files vertically and print a per-segment diagnostic
/// report (status / overlap / coarse / score / second / margin), then write the
/// result. `args` are the command-line arguments WITHOUT the program name.
/// This mirrors image-cat/stitch_experiment.py so the two can be diffed 1:1.
pub fn run(allocator: std.mem.Allocator, args: []const [*:0]const u8) !void {
    var filepaths = std.ArrayList([:0]const u8).initCapacity(allocator, 16) catch return error.OutOfMemory;
    defer filepaths.deinit(allocator);
    var output_path: [:0]const u8 = "stitched.png";
    var min_overlap_ratio: ?f32 = null;
    var max_overlap_ratio: ?f32 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = std.mem.span(args[i]);
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i < args.len) output_path = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, arg, "--max-overlap")) {
            i += 1;
            if (i < args.len) max_overlap_ratio = try std.fmt.parseFloat(f32, std.mem.span(args[i]));
        } else if (std.mem.eql(u8, arg, "--min-overlap")) {
            i += 1;
            if (i < args.len) min_overlap_ratio = try std.fmt.parseFloat(f32, std.mem.span(args[i]));
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            try filepaths.append(allocator, std.mem.span(args[i]));
        }
    }

    if (filepaths.items.len < 2) {
        std.debug.print("Error: stitch requires at least 2 input images\n", .{});
        return error.StitchEmptyInput;
    }

    var images = std.ArrayList(ImageBuffer).initCapacity(allocator, 16) catch return error.OutOfMemory;
    defer {
        for (images.items) |*img| img.deinit(allocator);
        images.deinit(allocator);
    }

    for (filepaths.items) |path| {
        const img = try png.loadPng(allocator, path);
        try images.append(allocator, img);
    }

    var opts = types.StitchOptions{};
    if (min_overlap_ratio) |m| opts.min_overlap_ratio = m;
    if (max_overlap_ratio) |m| opts.max_overlap_ratio = m;

    std.debug.print("Stitching {d} images...\n", .{images.items.len});
    var result = try stitch.stitchMultiple(allocator, images.items, opts);
    defer result.image.deinit(allocator);
    defer result.results.deinit(allocator);

    for (result.results.items, 0..) |r, idx| {
        std.debug.print("  [{d}] status={s} overlap={d} coarse={d} score={d:.4} 2nd={d:.4} margin={d:.4}\n", .{
            idx + 1, statusName(r.status), r.overlap, r.coarse_overlap, r.score, r.second_score, r.margin_ratio,
        });
    }
    std.debug.print("Final height: {d}px\n", .{result.image.height});

    var stitch_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
    defer stitch_buf.deinit();
    try png.writePng(allocator, stitch_buf.writer(), result.image);
    try util.writeFile(output_path, stitch_buf.items());

    std.debug.print("Stitched image saved to: {s}\n", .{output_path});
}
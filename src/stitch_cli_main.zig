const std = @import("std");
const stitch_cli = @import("stitch_cli.zig");

/// Standalone stitching entrypoint: `pinshot-stitch [options] frame1.png frame2.png ...`
pub fn main(init: std.process.Init.Minimal) !void {
    return stitch_cli.run(std.heap.page_allocator, init.args.vector[1..]);
}
const std = @import("std");
const wayland_mod = @import("wayland.zig");
const capture_mod = @import("capture.zig");
const overlay_ui = @import("overlay_ui.zig");
const png = @import("png.zig");
const clipboard = @import("app.zig");
const util = @import("util.zig");
const annotate = @import("annotate.zig");
const c = @import("c");

const WaylandConnection = wayland_mod.WaylandConnection;

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;

    const raw_args = init.args.vector;
    if (raw_args.len > 1) {
        const cmd = std.mem.span(raw_args[1]);
        if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
            printUsage();
            return;
        }
    }

    try runGuiMode(allocator);
}

fn printUsage() void {
    std.debug.print(
        \\pinshot - Screenshot tool with scroll-stitching for Hyprland
        \\
        \\Usage:
        \\  pinshot            Launch the interactive UI (select → annotate → scroll-capture → save / copy)
        \\  pinshot --help     Show this help
        \\
        \\For command-line image stitching, use the standalone binary:
        \\  pinshot-stitch <img1> <img2> [...] [-o out.png] [--min-overlap N] [--max-overlap N]
        \\
    , .{});
}

// ---- Mode: GUI (default) ----
fn runGuiMode(allocator: std.mem.Allocator) !void {
    const output_name = try getOutputName(allocator);

    // Connect to Wayland
    var conn = try WaylandConnection.init(allocator, output_name);
    defer conn.deinit();
    try wayland_mod.setupRegistry(&conn);
    try wayland_mod.getOutputInfo(&conn);

    if (conn.layer_shell == null) {
        std.debug.print("Error: zwlr_layer_shell_v1 not available\n", .{});
        return error.WaylandConnectionFailed;
    }

    // Run the layer shell selection overlay (stays on current workspace)
    var overlay = overlay_ui.SelectionOverlay.init(&conn, allocator);
    defer overlay.deinit();

    std.debug.print("Selection overlay active — drag to select, Enter to confirm, ESC to cancel\n", .{});

    const selection = try overlay.run();
    const action = overlay.getAction();

    if (selection) |sel| {
        std.debug.print("Selected: {}x{}+{}+{}\n", .{ sel.w, sel.h, sel.x, sel.y });

        // Handle scroll-capture stitching (frames were already stitched
        // incrementally in the overlay; this is just save + clipboard).
        // The result image and stitch-results lists stay owned by the
        // overlay (freed by its deinit); we only borrow them here.
        if (action == .ScrollSS or action == .ScrollCopy) {
            var result_img = overlay.getResultImage() orelse {
                std.debug.print("No scroll-capture result\n", .{});
                return;
            };
            // Bake annotations drawn before entering scroll mode, offset by the
            // border ring that scroll captures crop out of every frame.
            try annotate.compositeAll(allocator, &result_img, overlay.getAnnotations(), sel.x + capture_mod.BorderRing, sel.y + capture_mod.BorderRing);

            for (overlay.getStitchResults(), 0..) |r, idx| {
                std.debug.print("  Segment {d}: overlap={d}, score={d:.2}, confident={}\n", .{ idx + 2, r.overlap, r.score, r.confident });
            }

            if (action == .ScrollSS) {
                const home = std.c.getenv("HOME") orelse "/tmp";
                const save_dir = try std.fmt.allocPrint(allocator, "{s}/Pictures/pinshot", .{home});
                _ = c.mkdir(@ptrCast(save_dir.ptr), 0o755);
                const ts = @as(u64, @bitCast(c.time(null)));
                const path = try std.fmt.allocPrint(allocator, "{s}/pinshot_stitch_{d}.png", .{ save_dir, ts });
                var png_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
                defer png_buf.deinit();
                try png.writePng(allocator, png_buf.writer(), result_img);
                try util.writeFile(path, png_buf.items());
                std.debug.print("Stitched and saved: {s} ({d}x{d})\n", .{ path, result_img.width, result_img.height });
            }

            clipboard.copyToClipboard(allocator, result_img) catch {};
            std.debug.print("Copied to clipboard\n", .{});
            return;
        }

        // Normal single-frame capture
        var img = capture_mod.captureRegion(allocator, &conn, sel) catch |err| {
            std.debug.print("Capture failed: {}\n", .{err});
            return;
        };
        defer img.deinit(allocator);
        try annotate.compositeAll(allocator, &img, overlay.getAnnotations(), sel.x, sel.y);

        // Save to ~/Pictures/pinshot/
        const home = std.c.getenv("HOME") orelse "/tmp";
        const save_dir = try std.fmt.allocPrint(allocator, "{s}/Pictures/pinshot", .{home});
        _ = c.mkdir(@ptrCast(save_dir.ptr), 0o755);
        const path = try std.fmt.allocPrint(allocator, "{s}/pinshot_{d}.png", .{ save_dir, @as(u64, @bitCast(c.time(null))) });
        var png_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
        defer png_buf.deinit();
        try png.writePng(allocator, png_buf.writer(), img);
        try util.writeFile(path, png_buf.items());
        std.debug.print("Saved: {s}\n", .{path});

        // Copy to clipboard via GTK4
        clipboard.copyToClipboard(allocator, img) catch |err| {
            std.debug.print("Clipboard: {}\n", .{err});
        };
        std.debug.print("Copied to clipboard\n", .{});
    } else {
        std.debug.print("Cancelled\n", .{});
    }
}

// ---- Helpers ----
fn getOutputName(_: std.mem.Allocator) ![:0]const u8 {
    return "DP-1";
}

test "cli help" {
    printUsage();
}

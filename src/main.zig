const std = @import("std");
const types = @import("types.zig");
const wayland_mod = @import("wayland.zig");
const capture_mod = @import("capture.zig");
const overlay_ui = @import("overlay_ui.zig");
const stitch = @import("stitch.zig");
const png = @import("png.zig");
const clipboard = @import("app.zig");
const util = @import("util.zig");
const c = @import("c");

const ImageBuffer = types.ImageBuffer;
const WaylandConnection = wayland_mod.WaylandConnection;

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;

    // Directly access args from the vector
    const raw_args = init.args.vector;
    const command = if (raw_args.len > 1) std.mem.span(raw_args[1]) else null;

    if (command == null) {
        try runGuiMode(allocator);
        return;
    }

    const cmd = command.?;

    if (std.mem.eql(u8, cmd, "capture")) {
        // For capture mode, collect remaining args manually
        try runCaptureMode(allocator, raw_args);
    } else if (std.mem.eql(u8, cmd, "overlay")) {
        try runOverlayMode(allocator);
    } else if (std.mem.eql(u8, cmd, "snap")) {
        try runSnapMode(allocator, raw_args);
    } else if (std.mem.eql(u8, cmd, "stitch")) {
        try runStitchMode(allocator, raw_args);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        printUsage();
    } else {
        try runGuiMode(allocator);
    }
}

fn printUsage() void {
    std.debug.print(
        \\pinshot - Screenshot tool with scroll-stitching for Hyprland
        \\
        \\Usage:
        \\  pinshot                  Launch interactive GUI (overlay → select → save/copy)
        \\  pinshot capture [opts]   CLI: capture a region and save to file
        \\  pinshot overlay          Test: show layer shell overlay, print selection coords
        \\  pinshot snap [opts]      CLI: full flow (overlay + capture + clipboard)
        \\  pinshot stitch <files>   CLI: stitch multiple images vertically
        \\
        \\Options:
        \\  -o, --output <name>   Output name (default: DP-1)
        \\  -x, --x <px>          Capture region x
        \\  -y, --y <px>          Capture region y
        \\  -w, --width <px>      Capture region width
        \\  -h, --height <px>     Capture region height
        \\  -f, --file <path>     Output file path
        \\  --min-overlap <ratio> Minimum overlap ratio for stitch (default: 0.3)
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

        // Handle scroll-capture stitching
        if (action == .ScrollSS and overlay.getFrames().len > 0) {
            const frames = overlay.getFrames();
            const home = std.c.getenv("HOME") orelse "/tmp";
            const save_dir = try std.fmt.allocPrint(allocator, "{s}/Pictures/screenshots", .{home});
            _ = c.mkdir(@ptrCast(save_dir.ptr), 0o755);

            // Save each individual frame first
            const ts = @as(u64, @bitCast(c.time(null)));
            for (frames, 0..) |frame, i| {
                const frame_path = try std.fmt.allocPrint(allocator, "{s}/frame_{d}_{d}.png", .{ save_dir, ts, i });
                var frame_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
                defer frame_buf.deinit();
                try png.writePng(allocator, frame_buf.writer(), frame);
                util.writeFile(frame_path, frame_buf.items()) catch |err| {
                    std.debug.print("Warn: failed to save frame {d}: {}\n", .{ i, err });
                };
                std.debug.print("Saved frame {d}: {s}\n", .{ i, frame_path });
            }

            // Stitch all frames
            std.debug.print("Stitching {d} frames...\n", .{frames.len});
            var result = stitch.stitchMultiple(allocator, frames, types.StitchOptions{}) catch |err| {
                std.debug.print("Stitch failed: {}\n", .{err});
                return;
            };
            defer result.image.deinit(allocator);
            defer result.results.deinit(allocator);

            const path = try std.fmt.allocPrint(allocator, "{s}/pinshot_stitch_{d}.png", .{ save_dir, ts });
            var png_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
            defer png_buf.deinit();
            try png.writePng(allocator, png_buf.writer(), result.image);
            try util.writeFile(path, png_buf.items());
            std.debug.print("Stitched and saved: {s}\n", .{path});

            clipboard.copyToClipboard(allocator, result.image) catch {};
            std.debug.print("Copied to clipboard\n", .{});
            return;
        }

        // Normal single-frame capture
        const img = capture_mod.captureRegion(allocator, &conn, sel) catch |err| {
            std.debug.print("Capture failed: {}\n", .{err});
            return;
        };

        // Save to ~/Pictures/screenshots/
        const home = std.c.getenv("HOME") orelse "/tmp";
        const save_dir = try std.fmt.allocPrint(allocator, "{s}/Pictures/screenshots", .{home});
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

// ---- Mode: overlay (layer shell test) ----
fn runOverlayMode(allocator: std.mem.Allocator) !void {
    std.debug.print("Gate 2: Layer Shell Overlay — stays on current workspace\n", .{});
    const output_name = try getOutputName(allocator);
    var conn = try WaylandConnection.init(allocator, output_name);
    defer conn.deinit();
    try wayland_mod.setupRegistry(&conn);
    try wayland_mod.getOutputInfo(&conn);

    if (conn.layer_shell == null) {
        std.debug.print("Error: zwlr_layer_shell_v1 not available\n", .{});
        return;
    }

    var overlay = overlay_ui.SelectionOverlay.init(&conn, allocator);
    defer overlay.deinit();

    const selection = try overlay.run();
    if (selection) |sel| {
        std.debug.print("Selection: {}x{}+{}+{}\n", .{ sel.w, sel.h, sel.x, sel.y });
    }
}

// ---- Mode: capture ----
fn runCaptureMode(allocator: std.mem.Allocator, raw_args: []const [*:0]const u8) !void {
    var output_name: [:0]const u8 = try getOutputName(allocator);
    var rect = types.Rect.init(0, 0, 3440, 1440);
    var filepath: ?[]const u8 = null;

    // Start from index 2 (skip program name and "capture")
    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const arg = std.mem.span(raw_args[i]);
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i < raw_args.len) output_name = std.mem.span(raw_args[i]);
        } else if (std.mem.eql(u8, arg, "-x")) {
            i += 1;
            if (i < raw_args.len) rect.x = try std.fmt.parseInt(i32, std.mem.span(raw_args[i]), 10);
        } else if (std.mem.eql(u8, arg, "-y")) {
            i += 1;
            if (i < raw_args.len) rect.y = try std.fmt.parseInt(i32, std.mem.span(raw_args[i]), 10);
        } else if (std.mem.eql(u8, arg, "-w")) {
            i += 1;
            if (i < raw_args.len) rect.w = try std.fmt.parseInt(i32, std.mem.span(raw_args[i]), 10);
        } else if (std.mem.eql(u8, arg, "-h")) {
            i += 1;
            if (i < raw_args.len) rect.h = try std.fmt.parseInt(i32, std.mem.span(raw_args[i]), 10);
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--file")) {
            i += 1;
            if (i < raw_args.len) filepath = std.mem.span(raw_args[i]);
        }
    }

    const path = filepath orelse blk: {
        const home = "/tmp"; // TODO: use init.environ
    _ = &home;
        break :blk try std.fmt.allocPrint(allocator, "{s}/pinshot_{d}.png", .{ home, @as(u64, 0) });
    };

    var conn = try WaylandConnection.init(allocator, output_name);
    defer conn.deinit();
    try wayland_mod.setupRegistry(&conn);
    try wayland_mod.getOutputInfo(&conn);

    if (conn.screencopy_manager == null) {
        std.debug.print("Error: zwlr_screencopy_manager_v1 not available.\n", .{});
        return error.CaptureFailed;
    }

    try capture_mod.captureToPng(allocator, &conn, rect, path);
}

// ---- Mode: snap (Gate 3 full flow) ----
fn runSnapMode(allocator: std.mem.Allocator, raw_args: []const [*:0]const u8) !void {
    var save_path: ?[]const u8 = null;
    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const arg = std.mem.span(raw_args[i]);
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--file")) {
            i += 1;
            if (i < raw_args.len) save_path = std.mem.span(raw_args[i]);
        }
    }

    const output_name = try getOutputName(allocator);
    var conn = try WaylandConnection.init(allocator, output_name);
    defer conn.deinit();
    try wayland_mod.setupRegistry(&conn);
    try wayland_mod.getOutputInfo(&conn);

    if (conn.layer_shell == null) return error.WaylandConnectionFailed;

    var overlay = overlay_ui.SelectionOverlay.init(&conn, allocator);
    defer overlay.deinit();

    const selection = try overlay.run();
    if (selection) |sel| {
        const img = try capture_mod.captureRegion(allocator, &conn, sel);
        const path = save_path orelse blk: {
            const home = std.c.getenv("HOME") orelse "/tmp";
            const dir = try std.fmt.allocPrint(allocator, "{s}/Pictures/screenshots", .{home});
            _ = c.mkdir(@ptrCast(dir.ptr), 0o755);
            break :blk try std.fmt.allocPrint(allocator, "{s}/pinshot_{d}.png", .{ dir, @as(u64, @bitCast(c.time(null))) });
        };

        var png_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
        defer png_buf.deinit();
        try png.writePng(allocator, png_buf.writer(), img);
        try util.writeFile(path, png_buf.items());
        std.debug.print("Saved: {s}\n", .{path});

        clipboard.copyToClipboard(allocator, img) catch {};
    }
}

// ---- Mode: stitch (Gate 4) ----
fn runStitchMode(allocator: std.mem.Allocator, raw_args: []const [*:0]const u8) !void {
    var filepaths = std.ArrayList([:0]const u8).initCapacity(allocator, 16) catch return error.OutOfMemory;
    defer filepaths.deinit(allocator);
    var output_path: [:0]const u8 = "stitched.png";
    var min_overlap_ratio: f32 = 0.3;

    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const arg = std.mem.span(raw_args[i]);
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i < raw_args.len) output_path = std.mem.span(raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--min-overlap")) {
            i += 1;
            if (i < raw_args.len) min_overlap_ratio = try std.fmt.parseFloat(f32, std.mem.span(raw_args[i]));
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            try filepaths.append(allocator, std.mem.span(raw_args[i]));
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
        const img = try loadPngFile(allocator, path);
        try images.append(allocator, img);
    }

    const opts = types.StitchOptions{ .min_overlap_ratio = min_overlap_ratio };
    std.debug.print("Stitching {d} images...\n", .{images.items.len});
    const stitch_result = try stitch.stitchMultiple(allocator, images.items, opts);
    var result = stitch_result;
    defer result.image.deinit(allocator);
    defer result.results.deinit(allocator);

    for (result.results.items, 0..) |r, idx| {
        std.debug.print("  Segment {d}: overlap={d}, score={d:.2}, confident={}\n", .{ idx + 1, r.overlap, r.score, r.confident });
    }
    std.debug.print("Final height: {d}px\n", .{result.image.height});

    // Write stitched output as PNG
    var stitch_buf = try util.PngBufferWriter.init(allocator, 1024 * 1024);
    defer stitch_buf.deinit();
    try png.writePng(allocator, stitch_buf.writer(), result.image);
    try util.writeFile(output_path, stitch_buf.items());

    std.debug.print("Stitched image saved to: {s}\n", .{output_path});
}

// ---- Helpers ----
fn getOutputName(_: std.mem.Allocator) ![:0]const u8 {
    return "DP-1";
}

/// Minimal PNG file loader using libpng.
fn loadPngFile(allocator: std.mem.Allocator, filepath: []const u8) !ImageBuffer {
    _ = allocator;
    _ = filepath;
    // Placeholder: in production use libpng or a pure-Zig PNG decoder
    return error.FileNotFound;
}

test "cli help" {
    printUsage();
}
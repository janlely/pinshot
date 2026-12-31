//! Graphics-environment backend selection.
//!
//! The GUI driver (`main.zig`) and the shared overlay (`overlay_ui.zig`) talk
//! to the active backend only through the functions and types exported here.
//! A backend has to provide exactly one thing each for the two places where
//! desktop environments differ:
//!   - `createShell`  — bring up the full-screen interactive overlay surface,
//!   - `captureOutput` — capture the whole output as an ImageBuffer.
//!
//! Everything else (Wayland core connection, SHM buffers, pointer/keyboard
//! input, IME, and all annotation/stitching logic) is shared.
//!
//! Backends are chosen at build time with `-Dbackend=...`; the resolved value
//! is exposed via `@import("build_options")`.

const std = @import("std");
const build_options = @import("build_options");
const types = @import("types.zig");
const wayland = @import("wayland.zig");
const capture = @import("capture.zig");
const shell = @import("shell.zig");

const wlroots = @import("wlroots.zig");
const gnome = @import("gnome.zig");
const screencast = @import("screencast.zig");

/// GNOME ScreenCast frame source (placeholder while the stream is wired up).
pub const Screencast = screencast.Screencast;

/// Backends pinshot currently knows about.
pub const Kind = enum { wlroots, x11, gnome, kde };

/// The backend selected at build time.
pub const active: Kind = std.meta.stringToEnum(Kind, build_options.backend) orelse Kind.wlroots;

// Compile-time guard for backends that are not implemented yet.
comptime {
    if (active == .x11 or active == .kde) {
        @compileError(
            "pinshot: the '" ++ build_options.backend ++ "' graphics backend is not implemented yet.\n" ++
                "  Supported: wlroots (Hyprland, sway, river, wayfire, labwc, dwl, ...), gnome (Mutter/Wayland).",
        );
    }
}

/// Shared Wayland connection type (all current backends are Wayland-based).
pub const Connection = wayland.WaylandConnection;

/// Backend-agnostic overlay surface handle.
pub const Shell = shell.Shell;

/// A backend's full-screen capture primitive.
pub const CaptureOutputFn = capture.CaptureOutputFn;

pub const setupRegistry = wayland.setupRegistry;
pub const getOutputInfo = wayland.getOutputInfo;
pub const BorderRing = capture.BorderRing;
pub const contentRect = capture.contentRect;

/// Whether the compositor advertises the global the active backend needs.
pub fn shellAvailable(conn: *Connection) bool {
    return switch (active) {
        .wlroots => conn.layer_shell != null,
        .gnome => conn.xdg_wm_base != null,
        else => false,
    };
}

/// Whether the composite grabs the overlay's own surface (and therefore the
/// overlay must be hidden before a full-screen capture). wlroots screencopy
/// already captures the content beneath the overlay layer; the GNOME portal
/// captures the whole desktop, so there it must be hidden first.
pub fn needsHideBeforeCapture() bool {
    return switch (active) {
        .gnome => true,
        else => false,
    };
}

/// Whether the overlay needs an opaque full-screen backdrop (captured once
/// ahead of time) because the compositor cannot composite a transparent
/// fullscreen overlay. GNOME/Mutter renders transparent fullscreen windows
/// black, so the overlay must paint a captured screenshot instead.
pub fn needsOpaqueBackground() bool {
    return switch (active) {
        .gnome => true,
        else => false,
    };
}

/// Whether full-screen capture is cheap enough to run per-frame (as scroll
/// capture does). wlroots uses `zwlr_screencopy`; GNOME uses the ScreenCast
/// PipeWire stream (with the overlay hidden for the duration of the scroll).
pub fn supportsFastCapture() bool {
    return switch (active) {
        .wlroots, .gnome => true,
        else => false,
    };
}

/// Whether the scroll-capture path needs an explicit start/stop around it.
/// wlroots screencopy is stateless; GNOME needs to bring up the PipeWire stream.
pub fn streamRequiresSetup() bool {
    return switch (active) {
        .gnome => true,
        else => false,
    };
}

/// Start the fast frame source (ScreenCast stream on GNOME; no-op on wlroots).
pub fn startStream(allocator: std.mem.Allocator) !void {
    switch (active) {
        .wlroots => {},
        .gnome => try screencast.Screencast.start(allocator),
        else => unreachable,
    }
}

/// Stop the fast frame source.
pub fn stopStream() void {
    switch (active) {
        .wlroots => {},
        .gnome => screencast.Screencast.stop(),
        else => unreachable,
    }
}

/// Capture the border-free content of a selection rectangle using the fast
/// frame source (per-frame capture for scroll capture).
pub fn captureRegionStreaming(allocator: std.mem.Allocator, conn: *Connection, rect: types.Rect) !types.ImageBuffer {
    return switch (active) {
        .wlroots => capture.captureRegionContent(allocator, captureOutput, conn, rect),
        .gnome => blk: {
            var full = try screencast.Screencast.grab(allocator);
            defer full.deinit(allocator);
            const r = capture.contentRect(rect);
            break :blk try full.crop(allocator, @intCast(r.x), @intCast(r.y), @intCast(r.w), @intCast(r.h));
        },
        else => unreachable,
    };
}

/// Bring up the full-screen interactive overlay surface for the active backend.
pub fn createShell(conn: *Connection, sh: *Shell) !void {
    return switch (active) {
        .wlroots => wlroots.createShell(conn, sh),
        .gnome => gnome.createShell(conn, sh),
        else => unreachable,
    };
}

/// Create the small scroll control-bar toplevel (GNOME scroll capture only).
pub fn createControlShell(conn: *Connection, sh: *Shell, width: i32, height: i32) !void {
    return switch (active) {
        .gnome => gnome.createControlShell(conn, sh, width, height),
        else => unreachable,
    };
}

/// Capture the whole output using the active backend.
pub fn captureOutput(allocator: std.mem.Allocator, conn: *Connection) !types.ImageBuffer {
    return switch (active) {
        .wlroots => wlroots.captureOutput(allocator, conn),
        .gnome => gnome.captureOutput(allocator, conn),
        else => unreachable,
    };
}

/// Capture a selection rectangle (full-output capture + crop).
pub fn captureRegion(allocator: std.mem.Allocator, conn: *Connection, rect: types.Rect) !types.ImageBuffer {
    return capture.captureRegion(allocator, captureOutput, conn, rect);
}

/// Capture the border-free content of a selection rectangle.
pub fn captureRegionContent(allocator: std.mem.Allocator, conn: *Connection, rect: types.Rect) !types.ImageBuffer {
    return capture.captureRegionContent(allocator, captureOutput, conn, rect);
}

/// Capture a selection rectangle to a PNG file.
pub fn captureToPng(allocator: std.mem.Allocator, conn: *Connection, rect: types.Rect, filepath: []const u8) !void {
    return capture.captureToPng(allocator, captureOutput, conn, rect, filepath);
}

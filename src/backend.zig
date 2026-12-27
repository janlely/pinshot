//! Graphics-environment backend selection.
//!
//! The GUI driver (`main.zig`) talks to the active backend only through this
//! module. Each backend must provide the same surface used by the driver:
//!   - a connection representing the display/compositor,
//!   - an interactive selection overlay (drag a region, annotate, scroll-capture),
//!   - a region capture primitive.
//!
//! Backends are chosen at build time with `-Dbackend=...`; the resolved value is
//! exposed here via `@import("build_options")`.

const std = @import("std");
const build_options = @import("build_options");

/// Backends pinshot knows about. More are added as they are implemented.
pub const Kind = enum { wlroots, x11, gnome, kde };

/// The backend selected at build time.
pub const active: Kind = std.meta.stringToEnum(Kind, build_options.backend) orelse Kind.wlroots;

// Compile-time guard: only the wlroots backend is implemented so far.
comptime {
    if (active != .wlroots) {
        @compileError(
            "pinshot: the '" ++ build_options.backend ++ "' graphics backend is not implemented yet.\n" ++
                "  Supported today: wlroots (Hyprland, sway, river, wayfire, labwc, dwl, ...).\n" ++
                "  Planned        : x11, gnome, kde.\n" ++
                "  Hint           : build on a wlroots compositor, or run `zig build -Dbackend=wlroots`.",
        );
    }
}

/// The wlroots Wayland backend (Hyprland, sway, river, wayfire, labwc, dwl, …).
/// It is implemented by the existing Wayland modules and exposed under
/// backend-agnostic names so `main.zig` need not know the concrete types.
pub const wl = struct {
    pub const Connection = @import("wayland.zig").WaylandConnection;
    pub const SelectionOverlay = @import("overlay_ui.zig").SelectionOverlay;
    pub const setupRegistry = @import("wayland.zig").setupRegistry;
    pub const getOutputInfo = @import("wayland.zig").getOutputInfo;
    pub const captureRegion = @import("capture.zig").captureRegion;
    pub const BorderRing = @import("capture.zig").BorderRing;
};
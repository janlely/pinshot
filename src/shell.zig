//! Backend-agnostic overlay surface.
//!
//! Both desktop backends draw the same interactive selection overlay. They
//! differ only in *how* the surface is introduced to the compositor:
//!   - wlroots: a `zwlr_layer_surface_v1` (an overlay layer, no window),
//!   - GNOME:   an `xdg_toplevel` mapped fullscreen.
//!
//! A backend's `createShell` fills `wl_surface` plus the role object it owns
//! (`layer_surface` or `xdg_toplevel`/`xdg_surface`) and — after the first
//! configure — the pixel size of the surface. The shared overlay code then
//! renders into and reads from this struct without knowing which role it has.

const c = @import("c");

pub const Shell = struct {
    /// Shared Wayland surface that the overlay renders into.
    wl_surface: ?*c.wl_surface = null,

    /// wlroots layer-shell role (null on GNOME).
    layer_surface: ?*c.struct_zwlr_layer_surface_v1 = null,

    /// xdg-shell role (null on wlroots).
    xdg_surface: ?*c.struct_xdg_surface = null,
    xdg_toplevel: ?*c.struct_xdg_toplevel = null,

    /// Pixel size reported by the compositor's configure event.
    width: i32 = 0,
    height: i32 = 0,

    /// Set once the first configure has been acknowledged.
    configured: bool = false,

    /// Set when the compositor asks the surface to close.
    closed: bool = false,

    /// Destroy every surface/role object owned by this shell.
    pub fn destroy(self: *Shell) void {
        // Role objects must be destroyed before the underlying wl_surface.
        if (self.layer_surface) |s| c.zwlr_layer_surface_v1_destroy(s);
        if (self.xdg_toplevel) |t| c.xdg_toplevel_destroy(t);
        if (self.xdg_surface) |s| c.xdg_surface_destroy(s);
        if (self.wl_surface) |s| c.wl_surface_destroy(s);
        self.layer_surface = null;
        self.xdg_toplevel = null;
        self.xdg_surface = null;
        self.wl_surface = null;
    }

    /// Make the overlay surface fully transparent so a full-screen capture
    /// sees the desktop beneath it rather than our own dim mask and toolbar.
    /// Needed by capture backends that grab the whole composition (the GNOME
    /// screenshot portal); a no-op for backends that already exclude the
    /// overlay layer. The next `render()` re-attaches a real buffer.
    pub fn hide(self: *Shell, display: ?*c.wl_display) void {
        const s = self.wl_surface orelse return;
        c.wl_surface_attach(s, null, 0, 0);
        c.wl_surface_commit(s);
        if (display) |d| _ = c.wl_display_roundtrip(d);
    }
};

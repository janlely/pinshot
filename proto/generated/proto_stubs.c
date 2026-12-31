// Stubs for unused Wayland protocol interface symbols
#include "wayland-client.h"

// From ext-image-capture-source (references foreign toplevel)
extern const struct wl_interface ext_foreign_toplevel_handle_v1_interface;
const struct wl_interface ext_foreign_toplevel_handle_v1_interface = {
    .name = "ext_foreign_toplevel_handle_v1",
    .version = 1,
    .method_count = 0,
    .methods = 0,
    .event_count = 0,
    .events = 0,
};

// Note: xdg_popup_interface was previously stubbed here for wlr-layer-shell,
// but it is now defined by the real xdg-shell-protocol.c generated client code.
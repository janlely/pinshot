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

// From wlr-layer-shell (references xdg_popup)
extern const struct wl_interface xdg_popup_interface;
const struct wl_interface xdg_popup_interface = {
    .name = "xdg_popup",
    .version = 1,
    .method_count = 0,
    .methods = 0,
    .event_count = 0,
    .events = 0,
};
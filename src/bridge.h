// C bridge header for pinshot - all C library includes for Zig interop
// This file is processed by Zig's addTranslateC to generate Zig bindings.

// Required for memfd_create and other Linux-specific APIs
#define _GNU_SOURCE
#define _POSIX_C_SOURCE 200809L

// Wayland core
#include <wayland-client.h>
#include <wayland-client-protocol.h>
#include <wayland-cursor.h>

// System
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>
#include <poll.h>
#include <pthread.h>

// Generated protocol headers
#include "ext-image-capture-source-v1-client.h"
#include "ext-image-copy-capture-v1-client.h"
#include "wlr-layer-shell-unstable-v1-client.h"
#include "wlr-screencopy-unstable-v1-client.h"
#include "text-input-unstable-v3-client.h"
#include "xdg-shell-client-protocol.h"

// Cairo for drawing
#include <cairo/cairo.h>

// GTK4 for GUI
#include <gtk/gtk.h>
#include <gdk/gdk.h>
#include <gdk/wayland/gdkwayland.h>

// GLib / GIO (GDBus portal capture + clipboard)
#include <glib.h>
#include <gio/gio.h>

// PipeWire (ScreenCast portal frame capture)
#include <pipewire/pipewire.h>
#include <spa/utils/type.h>

// zlib for PNG compression
#include <zlib.h>

// libpng for PNG decoding
#include <png.h>
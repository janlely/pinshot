# pinshot

A screenshot tool for Linux Wayland compositors with a full annotation
toolbar and vertical scroll-capture stitching, written in
[Zig](https://ziglang.org/). It ships two desktop backends — one for wlroots
compositors (Hyprland, Sway, River, …) and one for GNOME/Mutter — plus the
ability to add more.

## Screenshots

**Annotation** — tool toolbar, the per-tool sub-toolbar, and annotations applied
live on the selection:

<p align="center"><img src="annotation.png" width="720" alt="Annotation mode"></p>

**Scroll capture** — a fixed region is scrolled and stitched automatically, with
a live thumbnail preview growing beside the selection:

<p align="center"><img src="scroll-capture.png" width="720" alt="Scroll capture mode"></p>

**Scroll capture on GNOME (Ubuntu 26.04, Wayland)** — the same scroll-and-stitch
flow via the ScreenCast/PipeWire backend, with a compact draggable preview panel:

<p align="center"><img src="scroll-ubuntu.png" width="720" alt="Scroll capture on GNOME"></p>

## Features

- **Selection overlay** — full-screen semi-transparent mask with drag-to-select.
- **Annotation** — freehand pencil, rectangle, ellipse, line, arrow, mosaic
  (block-mean / blur / solid fill) and text (with IME support), each with a
  sub-toolbar for stroke size, opacity and color, plus an undo stack.
- **Output** — save to `~/Pictures/pinshot` and copy to the clipboard as
  `image/png`.
- **Scroll capture** — lock a fixed region, scroll the page and stitch the
  captured frames automatically, with a live thumbnail preview of the result.
- **Polish** — icon-only toolbar (embedded SVG icons), smart toolbar placement,
  blinking text caret, crosshair/default cursor states, keyboard shortcuts.

## Requirements

### Tested environments

- **wlroots backend** — NixOS, Wayland + **Hyprland 0.57** (single `DP-1` output,
  3440×1440, scale 1, `XRGB8888`).
- **GNOME backend** — **Ubuntu 26.04 LTS**, Wayland + **GNOME (Mutter)**, in a
  virtual machine (single 1280×800 output).

### Per-backend requirements

- **wlroots backend** — a compositor exposing `zwlr_layer_shell_v1` and
  `zwlr_screencopy_manager_v1`.
- **GNOME backend** — GNOME on Wayland (Mutter) with `xdg-desktop-portal` and its
  screenshot + ScreenCast backends (`org.freedesktop.portal.Screenshot` /
  `org.freedesktop.portal.ScreenCast`). Scroll capture needs PipeWire.
- Zig `0.17`, GTK4, cairo, libpng, zlib, PipeWire (`libpipewire-0.3`) and the
  usual Wayland dev headers.

A Nix flake pins the exact build environment:

```sh
nix develop    # or run `direnv allow` (uses `use nix`)
```

## Build

```sh
zig build                      # builds ./zig-out/bin/pinshot, pinshot-stitch, pinshot-screencast-test
zig build -Dbackend=gnome      # build the GNOME backend
zig build -Dbackend=wlroots    # build the wlroots backend (also the default)
zig build run                  # build and launch the interactive UI
zig build test                 # unit + integration tests
```

`-Dbackend=auto` (the default) picks a backend from the build environment's
`XDG_CURRENT_DESKTOP` / `XDG_SESSION_DESKTOP`.

The `pinshot-screencast-test` binary isolates the GNOME ScreenCast → PipeWire →
PNG-sequence capture pipeline for debugging, independent of the GUI.

## Usage

```sh
pinshot                     # interactive: select → annotate → scroll-capture → save / copy
pinshot --help              # show help
pinshot-stitch a.png b.png  # stitch multiple PNGs vertically → stitched.png
```

`pinshot-stitch` options: `-o/--output <path>` (default `stitched.png`),
`--min-overlap <ratio>` (default `0.25`), `--max-overlap <ratio>` (default `0.98`).

### Interactive controls

| Context        | Key            | Action                        |
|----------------|----------------|-------------------------------|
| selection      | drag           | draw selection box            |
| annotating     | `Enter`        | save                          |
| annotating     | `Esc`          | exit                          |
| text input     | letters/digits | type (via fcitx / IME)        |
| text input     | `Backspace`    | delete last character         |
| text input     | `Enter`        | commit text                   |
| text input     | `Esc`          | cancel text                   |
| scroll capture | `Enter`        | save                          |
| scroll capture | `Esc`          | cancel / exit                 |

## Architecture

The feature logic (selection, annotation, stitching, toolbar, scroll capture)
is backend-agnostic. The two things that differ between desktop environments —
how the overlay surface is created and how a full screen is captured — live in
per-backend modules behind `backend.zig`, selected at build time.

```
src/
├── main.zig        GUI entry point and flow
├── overlay_ui.zig  shared overlay: toolbar, sub-toolbar, input, scroll capture
├── backend.zig     build-time backend selection + neutral wrappers
├── shell.zig       backend-agnostic overlay surface handle
├── wlroots.zig     wlroots backend: layer-shell overlay + zwlr_screencopy
├── gnome.zig       GNOME backend: xdg_toplevel overlay + screenshot portal
├── screencast.zig  GNOME ScreenCast portal + PipeWire frame source
├── screencast_test.zig  standalone ScreenCast/PipeWire capture test binary
├── capture.zig     stride-aware region cropping (takes a capture primitive)
├── stitch.zig      gradient/OTSU mask, coarse-to-fine overlap search, vertical stitch
├── stitch_cli.zig  standalone `pinshot-stitch` CLI (per-segment report)
├── stitch_cli_main.zig  `pinshot-stitch` entry point
├── annotate.zig    annotation model and export-time compositing
├── svg.zig         minimal SVG renderer for the embedded icon set
├── png.zig         PNG encode/decode (libpng + zlib)
├── app.zig         GTK4 clipboard (image/png)
├── wayland.zig     Wayland connection, registry, SHM buffers
├── types.zig       shared geometry/image types
└── util.zig        small helpers (PNG buffer writer, file I/O)
```

The overlay is rendered with cairo into a shared SHM buffer; only the surface
role differs (`zwlr_layer_surface_v1` on wlroots, a fullscreen `xdg_toplevel` on
GNOME). Mosaic effects are applied to a captured base image live, so they are
visible in the overlay; the remaining annotations are composited at export time.

## Notes

- **GNOME selection/annotation** uses an opaque frozen backdrop: the whole
  desktop is captured once at launch (via the screenshot portal) and the
  full-screen overlay paints that image, sidestepping Mutter's lack of alpha
  blending for fullscreen `xdg_toplevel` windows.
- **GNOME scroll capture** hides the full-screen overlay, lets the user scroll
  the live app, and reads frames from the `org.freedesktop.portal.ScreenCast`
  portal over a PipeWire stream. A small draggable preview panel (with an `L`/`R`
  hint for which side it should sit on) shows the stitched thumbnail, frame
  count, overlap/confidence, and Undo / Pause / Done controls.

- **Mosaic** has three modes — block-mean (area-average pixelation), blur
  (separable box blur) and solid fill — applied to the base pixels live.
- **Text** annotations use `zwp_text_input_v3`, so fcitx (e.g. Chinese) input is
  supported.
- **Clipboard** on Wayland is dropped when the owning client disconnects, so
  copy forks a small background process that keeps serving the selection after
  the main process exits. A clipboard manager (e.g. `cliphist`, `wl-clip-persist`)
  can take it over instead.

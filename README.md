# pinshot

A screenshot tool for Hyprland with a full annotation toolbar and vertical
scroll-capture stitching, written in [Zig](https://ziglang.org/).

## Features

- **Selection overlay** — full-screen semi-transparent mask with drag-to-select.
- **Annotation** — freehand pencil, rectangle, ellipse, line, arrow, mosaic
  (pixelation) and text, each with a sub-toolbar for stroke size, opacity and
  color, plus an undo stack.
- **Output** — save to `~/Pictures/pinshot` and copy to the clipboard as
  `image/png`.
- **Scroll capture** — lock a fixed region, scroll the page and stitch the
  captured frames vertically with a foreground-weighted MAE overlap search.
- **Polish** — icon-only toolbar (embedded SVG icons), blinking text caret,
  crosshair/default cursor states, keyboard shortcuts.

## Requirements

- A Wayland compositor exposing `zwlr_layer_shell_v1` and
  `zwlr_screencopy_manager_v1`. Tested on Hyprland 0.57 (single `DP-1` output,
  3440×1440, scale 1, `XRGB8888`).
- Zig `0.17`, GTK4, cairo, libpng, zlib and the usual Wayland dev headers.

A Nix flake pins the exact build environment:

```sh
nix develop    # or run `direnv allow` (uses `use nix`)
```

## Build

```sh
zig build      # builds ./zig-out/bin/pinshot and ./zig-out/bin/pinshot-stitch
zig build run  # build and launch the interactive UI
zig build test # unit + integration tests
```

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
| text input     | letters/digits | type (ASCII only)             |
| text input     | `Backspace`    | delete last character         |
| text input     | `Enter`        | commit text                   |
| text input     | `Esc`          | cancel text                   |
| scroll capture | `a`            | grab next frame               |
| scroll capture | `Enter`        | save                          |
| scroll capture | `Esc`          | cancel / exit                 |

## Architecture

```
src/
├── main.zig          GUI entry point and flow
├── overlay_ui.zig    layer-shell overlay, toolbar, sub-toolbar, input
├── capture.zig       wlr_screencopy capture + stride-aware cropping
├── stitch.zig        gradient/OTSU mask, coarse-to-fine overlap search, vertical stitch
├── stitch_cli.zig    standalone `pinshot-stitch` CLI (per-segment report)
├── stitch_cli_main.zig  `pinshot-stitch` entry point
├── annotate.zig      annotation model and export-time compositing
├── svg.zig           minimal SVG renderer for the embedded icon set
├── png.zig           PNG encode/decode (libpng + zlib)
├── app.zig           GTK4 clipboard (image/png)
├── wayland.zig       Wayland connection, registry, SHM buffers
├── types.zig         shared geometry/image types
└── util.zig          small helpers (PNG buffer writer, file I/O)
```

The overlay is rendered with cairo into a `zwlr_layer_surface_v1` buffer; the
pixel-accurate capture uses `zwlr_screencopy_manager_v1`. Annotation layers are
kept separate from the base image and composited only at export time.

## Notes

- **Mosaic** is applied to the base pixels at export as area-average
  downscaling + nearest-neighbor upscaling; the live preview shows a grid hint.
- **Text** annotations accept basic ASCII characters only (no IME).
- **Clipboard** on Wayland is dropped when the owning client disconnects, so
  copy forks a small background process that keeps serving the selection after
  the main process exits. A clipboard manager (e.g. `cliphist`, `wl-clip-persist`)
  can take it over instead.

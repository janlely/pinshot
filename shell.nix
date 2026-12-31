{ pkgs ? import <nixpkgs> { } }:

let
  # All packages needed at build time
  buildInputs = with pkgs; [
    zig_0_17
    pkg-config
    wayland
    wayland-protocols
    gtk4
    gdk-pixbuf
    cairo
    pango
    zlib
    libpng
    glib
    harfbuzz
    pixman
    fontconfig
    freetype
    libxkbcommon
    pipewire
  ];

  # Compute PKG_CONFIG_PATH from all packages
  pkgConfigPath = pkgs.lib.concatStringsSep ":" (
    builtins.filter (p: p != "") (
      builtins.concatMap (pkg: [
        (if builtins.pathExists "${pkg}/lib/pkgconfig" then "${pkg}/lib/pkgconfig" else "")
        (if builtins.pathExists "${pkg}/share/pkgconfig" then "${pkg}/share/pkgconfig" else "")
      ]) buildInputs
    )
  );

  # Compute LIBRARY_PATH
  libPath = pkgs.lib.concatStringsSep ":" (
    builtins.filter (p: p != "") (
      map (pkg: if builtins.pathExists "${pkg}/lib" then "${pkg}/lib" else "") buildInputs
    )
  );

  # pkg-config lookup at shell evaluation time (runs pkgs listed)
  pkgConfigPkgs = [
    "wayland-client" "wayland-cursor" "gtk4" "cairo" "zlib"
    "gdk-pixbuf-2.0" "libpng16" "glib-2.0" "pango" "harfbuzz"
    "freetype2" "pixman-1" "fontconfig" "libpipewire-0.3"
  ];

  # Script to extract -I flags at shell start
  includeScript = ''
    for pkg in ${pkgs.lib.concatStringsSep " " pkgConfigPkgs}; do
      if pkg-config --exists "$pkg" 2>/dev/null; then
        for dir in $(pkg-config --cflags-only-I "$pkg" 2>/dev/null | sed 's/^-I//' | sed 's/ -I/ /g'); do
          PINSHOT_INCLUDE_PATH="$PINSHOT_INCLUDE_PATH:$dir"
        done
      fi
    done
    export PINSHOT_INCLUDE_PATH
  '';

in
pkgs.mkShell {
  name = "pinshot-dev";

  packages = buildInputs;

  PKG_CONFIG_PATH = pkgConfigPath;
  LIBRARY_PATH = libPath;

  shellHook = ''
    export PINSHOT_INCLUDE_PATH=""
    ${includeScript}
    echo "pinshot dev environment ready"
    echo "  zig:  $(zig version)"
    echo "  gtk4: $(pkg-config --modversion gtk4 2>/dev/null)"
  '';
}
{
  description = "pinshot - Screenshot tool with scroll-stitching for Hyprland";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      devShells = forAllSystems (pkgs:
        {
          default = pkgs.mkShell {
            name = "pinshot-dev";

            packages = with pkgs; [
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
            ];

            shellHook = ''
              # Build PKG_CONFIG_PATH from all package outputs
              export PKG_CONFIG_PATH=""
              for pkg in $buildInputs; do
                for dir in lib/pkgconfig share/pkgconfig; do
                  if [ -d "$pkg/$dir" ]; then
                    export PKG_CONFIG_PATH="$PKG_CONFIG_PATH:$pkg/$dir"
                  fi
                done
              done

              # Build LIBRARY_PATH from all package outputs
              export LIBRARY_PATH=""
              for pkg in $buildInputs; do
                if [ -d "$pkg/lib" ]; then
                  export LIBRARY_PATH="$LIBRARY_PATH:$pkg/lib"
                fi
              done

              # Build PINSHOT_INCLUDE_PATH from pkg-config (needed by zig build translate-c)
              export PINSHOT_INCLUDE_PATH=""
              for pkg in wayland-client wayland-cursor gtk4 cairo zlib gdk-pixbuf-2.0 libpng16 glib-2.0 pango harfbuzz freetype2 pixman-1 fontconfig; do
                if pkg-config --exists "$pkg" 2>/dev/null; then
                  for dir in $(pkg-config --cflags-only-I "$pkg" 2>/dev/null | sed 's/^-I//' | sed 's/ -I/ /g'); do
                    export PINSHOT_INCLUDE_PATH="$PINSHOT_INCLUDE_PATH:$dir"
                  done
                fi
              done

              echo "pinshot dev environment ready"
              echo "  zig:  $(zig version)"
              echo "  gtk4: $(pkg-config --modversion gtk4 2>/dev/null || echo '?')"
            '';
          };
        }
      );
    };
}
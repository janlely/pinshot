{
  description = "pinshot - Screenshot tool with scroll-stitching for Hyprland";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # Everything needed to compile (headers for translate-c) and link against.
      buildInputs = pkgs: with pkgs; [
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

      pkgConfigPath = pkgs:
        lib.concatStringsSep ":" (lib.filter (p: p != "") (lib.concatMap (p: [
          (if builtins.pathExists "${p}/lib/pkgconfig" then "${p}/lib/pkgconfig" else "")
          (if builtins.pathExists "${p}/share/pkgconfig" then "${p}/share/pkgconfig" else "")
        ]) (buildInputs pkgs)));

      libPath = pkgs:
        lib.concatStringsSep ":" (lib.filter (p: p != "") (map (p: if builtins.pathExists "${p}/lib" then "${p}/lib" else "") (buildInputs pkgs)));

      # pkg-config lookups used to build the translate-c include path.
      pkgConfigPkgs = [
        "wayland-client" "wayland-cursor" "gtk4" "cairo" "zlib"
        "gdk-pixbuf-2.0" "libpng16" "glib-2.0" "pango" "harfbuzz"
        "freetype2" "pixman-1" "fontconfig" "libpipewire-0.3"
      ];

      includeScript = ''
        export PINSHOT_INCLUDE_PATH=""
        for pkg in ${lib.concatStringsSep " " pkgConfigPkgs}; do
          if pkg-config --exists "$pkg" 2>/dev/null; then
            for dir in $(pkg-config --cflags-only-I "$pkg" 2>/dev/null | sed 's/^-I//' | sed 's/ -I/ /g'); do
              PINSHOT_INCLUDE_PATH="$PINSHOT_INCLUDE_PATH:$dir"
            done
          fi
        done
        export PINSHOT_INCLUDE_PATH
      '';

      pinshot = pkgs: pkgs.stdenv.mkDerivation {
        pname = "pinshot";
        version = "0.1.0";
        src = lib.cleanSource self;
        nativeBuildInputs = buildInputs pkgs;
        PKG_CONFIG_PATH = pkgConfigPath pkgs;
        LIBRARY_PATH = libPath pkgs;
        buildPhase = ''
          ${includeScript}
          zig build -Doptimize=ReleaseSafe --prefix $out
        '';
        installPhase = ":";
        meta = with lib; {
          description = "Screenshot tool with scroll-stitching for Hyprland";
          mainProgram = "pinshot";
          platforms = platforms.linux;
        };
      };

      devShell = pkgs: pkgs.mkShell {
        name = "pinshot-dev";
        packages = buildInputs pkgs;
        PKG_CONFIG_PATH = pkgConfigPath pkgs;
        LIBRARY_PATH = libPath pkgs;
        shellHook = ''
          export PINSHOT_INCLUDE_PATH=""
          ${includeScript}
          echo "pinshot dev environment ready"
          echo "  zig:  $(zig version)"
          echo "  gtk4: $(pkg-config --modversion gtk4 2>/dev/null)"
        '';
      };
    in
    {
      packages = forAllSystems (pkgs: {
        default = pinshot pkgs;
        pinshot = pinshot pkgs;
      });

      devShells = forAllSystems (pkgs: {
        default = devShell pkgs;
      });
    };
}
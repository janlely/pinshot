const std = @import("std");

/// `pkg-config` package names whose `--cflags-only-I` output provides the
/// versioned header dirs (gtk-4.0, glib-2.0, pango-1.0, …) that a plain
/// `/usr/include` probe cannot find on a distro install.
const pkg_config_pkgs = [_][]const u8{
    "wayland-client",  "wayland-cursor", "gtk4",      "cairo",    "zlib",
    "gdk-pixbuf-2.0",  "libpng16",       "glib-2.0",  "gio-2.0",  "gobject-2.0",
    "pango",           "harfbuzz",       "freetype2", "pixman-1", "fontconfig",
    "libpipewire-0.3",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Select the graphics-environment backend at build time (`-Dbackend=...`)
    // and expose it to the Zig code via `@import("build_options")`.
    const backend = resolveBackend(b);
    const backend_opts = b.addOptions();
    backend_opts.addOption([]const u8, "backend", backend);
    root_module.addOptions("build_options", backend_opts);

    // Icons live in `icons/` (outside the main module's `src/` package root),
    // so they are embedded through a dedicated module rooted at `icons/`.
    const icons_module = b.createModule(.{
        .root_source_file = b.path("icons/icons.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_module.addImport("icons", icons_module);

    // Translate C headers
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/bridge.h"),
        .target = target,
        .optimize = optimize,
    });

    // Project include paths
    translate_c.addIncludePath(b.path("proto/generated"));
    translate_c.addIncludePath(b.path("."));
    translate_c.addIncludePath(b.path("proto"));

    // Include dirs for the versioned SDK headers (gtk-4.0, glib-2.0, …) that
    // plain `/usr/include` probing cannot find on distro installs. Discover
    // them via pkg-config when available; `PINSHOT_INCLUDE_PATH` stays as an
    // explicit override (used by the Nix dev shell).
    for (pkg_config_pkgs) |pkg| {
        var exit_code: u8 = 0;
        const out = b.runAllowFail(&.{ "pkg-config", "--cflags-only-I", pkg }, &exit_code, .ignore) catch continue;
        var it = std.mem.tokenizeAny(u8, out, " \t\r\n");
        while (it.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "-I")) {
                const dir = tok[2..];
                if (dir.len > 0) {
                    translate_c.addIncludePath(.{ .cwd_relative = dir });
                }
            }
        }
    }

    if (b.graph.environ_map.get("PINSHOT_INCLUDE_PATH")) |paths_str| {
        var iter = std.mem.splitScalar(u8, paths_str, ':');
        while (iter.next()) |path| {
            if (path.len > 0) {
                translate_c.addIncludePath(.{ .cwd_relative = path });
            }
        }
    }

    const c_module = translate_c.createModule();
    root_module.addImport("c", c_module);

    // Link system libraries
    root_module.linkSystemLibrary("wayland-client", .{});
    root_module.linkSystemLibrary("wayland-cursor", .{});
    root_module.linkSystemLibrary("gtk4", .{});
    root_module.linkSystemLibrary("cairo", .{});
    root_module.linkSystemLibrary("z", .{});
    root_module.linkSystemLibrary("gdk_pixbuf-2.0", .{});
    root_module.linkSystemLibrary("png16", .{});
    root_module.linkSystemLibrary("pipewire-0.3", .{});

    // Compile generated protocol C code
    const proto_sources = [_][]const u8{
        "proto/generated/ext-image-capture-source-v1-client.c",
        "proto/generated/ext-image-copy-capture-v1-client.c",
        "proto/generated/wlr-layer-shell-unstable-v1-client.c",
        "proto/generated/wlr-screencopy-unstable-v1-client.c",
        "proto/generated/text-input-unstable-v3-client.c",
        "proto/generated/xdg-shell-protocol.c",
    };
    for (proto_sources) |src_path| {
        root_module.addCSourceFile(.{ .file = b.path(src_path), .flags = &.{"-std=c11"} });
    }
    // Stub symbols for unused protocol dependencies
    root_module.addCSourceFile(.{ .file = b.path("proto/generated/proto_stubs.c"), .flags = &.{"-std=c11"} });

    const exe = b.addExecutable(.{
        .name = "pinshot",
        .root_module = root_module,
    });

    b.installArtifact(exe);

    // Standalone stitching CLI (independent of the GUI binary), for 1:1
    // comparison against image-cat/stitch_experiment.py.
    const stitch_cli_module = b.createModule(.{
        .root_source_file = b.path("src/stitch_cli_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    stitch_cli_module.addImport("c", c_module);
    stitch_cli_module.linkSystemLibrary("png16", .{});
    stitch_cli_module.linkSystemLibrary("z", .{});
    const stitch_cli_exe = b.addExecutable(.{
        .name = "pinshot-stitch",
        .root_module = stitch_cli_module,
    });
    b.installArtifact(stitch_cli_exe);

    // Standalone ScreenCast + PipeWire frame-capture test binary (independent
    // of the GUI; verifies portal connection, stream frames, ROI crop, PNG dump).
    const screencast_test_module = b.createModule(.{
        .root_source_file = b.path("src/screencast_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    screencast_test_module.addImport("c", c_module);
    screencast_test_module.linkSystemLibrary("pipewire-0.3", .{});
    screencast_test_module.linkSystemLibrary("gtk4", .{});
    screencast_test_module.linkSystemLibrary("png16", .{});
    screencast_test_module.linkSystemLibrary("z", .{});
    const screencast_test_exe = b.addExecutable(.{
        .name = "pinshot-screencast-test",
        .root_module = screencast_test_module,
    });
    b.installArtifact(screencast_test_exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the application");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/stitch.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.linkSystemLibrary("z", .{});
    const tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // PNG codec test (needs the C bridge + zlib/libpng)
    const png_test_mod = b.createModule(.{
        .root_source_file = b.path("src/png.zig"),
        .target = target,
        .optimize = optimize,
    });
    png_test_mod.addImport("c", c_module);
    png_test_mod.linkSystemLibrary("z", .{});
    png_test_mod.linkSystemLibrary("png16", .{});
    const png_tests = b.addTest(.{
        .root_module = png_test_mod,
    });
    const run_png_tests = b.addRunArtifact(png_tests);
    test_step.dependOn(&run_png_tests.step);

    // Integration test (PNG encode/decode + stitching pipeline)
    const integration_test_mod = b.createModule(.{
        .root_source_file = b.path("src/integration_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_test_mod.addImport("c", c_module);
    integration_test_mod.linkSystemLibrary("z", .{});
    integration_test_mod.linkSystemLibrary("png16", .{});
    const integration_tests = b.addTest(.{
        .root_module = integration_test_mod,
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);
    test_step.dependOn(&run_integration_tests.step);

    // Annotation compositing test (needs the C bridge + Cairo)
    const annotate_test_mod = b.createModule(.{
        .root_source_file = b.path("src/annotate.zig"),
        .target = target,
        .optimize = optimize,
    });
    annotate_test_mod.addImport("c", c_module);
    annotate_test_mod.linkSystemLibrary("cairo", .{});
    const annotate_tests = b.addTest(.{
        .root_module = annotate_test_mod,
    });
    const run_annotate_tests = b.addRunArtifact(annotate_tests);
    test_step.dependOn(&run_annotate_tests.step);

    // SVG icon renderer test (needs the C bridge + Cairo)
    const svg_test_mod = b.createModule(.{
        .root_source_file = b.path("src/svg.zig"),
        .target = target,
        .optimize = optimize,
    });
    svg_test_mod.addImport("c", c_module);
    svg_test_mod.linkSystemLibrary("cairo", .{});
    const svg_tests = b.addTest(.{
        .root_module = svg_test_mod,
    });
    const run_svg_tests = b.addRunArtifact(svg_tests);
    test_step.dependOn(&run_svg_tests.step);

    // ScreenCast/PipeWire frame-copy test (pure copyStrided; needs the C bridge
    // for the imported PipeWire/GIO types)
    const screencast_test_mod = b.createModule(.{
        .root_source_file = b.path("src/screencast.zig"),
        .target = target,
        .optimize = optimize,
    });
    screencast_test_mod.addImport("c", c_module);
    screencast_test_mod.linkSystemLibrary("pipewire-0.3", .{});
    screencast_test_mod.linkSystemLibrary("gtk4", .{});
    const screencast_tests = b.addTest(.{
        .root_module = screencast_test_mod,
    });
    const run_screencast_tests = b.addRunArtifact(screencast_tests);
    test_step.dependOn(&run_screencast_tests.step);
}

/// Case-insensitive substring test (std.ascii has eqlIgnoreCase, not a
/// case-insensitive indexOf).
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Resolve the requested backend to a concrete name, auto-detecting from the
/// build environment when `-Dbackend=auto` (the default).
fn resolveBackend(b: *std.Build) []const u8 {
    const requested = b.option([]const u8, "backend", "Graphics backend: auto, wlroots, x11, gnome, kde (default: auto)") orelse "auto";
    if (!std.mem.eql(u8, requested, "auto")) return requested;

    const env = b.graph.environ_map;
    const session_type = env.get("XDG_SESSION_TYPE") orelse "";
    const is_wayland = env.get("WAYLAND_DISPLAY") != null or std.mem.eql(u8, session_type, "wayland");
    const is_x11 = env.get("DISPLAY") != null or std.mem.eql(u8, session_type, "x11");

    if (is_wayland) {
        // We could also probe the running compositor at runtime, but the build
        // environment's desktop name is a reliable enough signal for "auto".
        const desktop = env.get("XDG_CURRENT_DESKTOP") orelse env.get("XDG_SESSION_DESKTOP") orelse "";
        if (containsIgnoreCase(desktop, "gnome")) return "gnome";
        if (containsIgnoreCase(desktop, "plasma") or containsIgnoreCase(desktop, "kde")) return "kde";
        return "wlroots";
    }
    if (is_x11) return "x11";

    // No detectable session (e.g. inside a Nix build sandbox): default to wlroots.
    return "wlroots";
}

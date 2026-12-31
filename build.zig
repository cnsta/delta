const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);

    const scanner = @import("wayland").Scanner.create(b, .{});
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");
    scanner.addSystemProtocol("staging/single-pixel-buffer/single-pixel-buffer-v1.xml");
    scanner.addSystemProtocol("staging/ext-data-control/ext-data-control-v1.xml");
    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addCustomProtocol(b.path("protocol/river-window-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-xkb-bindings-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-layer-shell-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-output-management-unstable-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-layer-shell-unstable-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-input-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-libinput-config-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-xkb-config-v1.xml"));
    scanner.generate("river_window_manager_v1", 7);
    scanner.generate("river_xkb_bindings_v1", 3);
    scanner.generate("river_layer_shell_v1", 1);
    scanner.generate("zwlr_output_manager_v1", 4);
    scanner.generate("zwlr_layer_shell_v1", 1);
    scanner.generate("river_input_manager_v1", 2);
    scanner.generate("river_libinput_config_v1", 2);
    scanner.generate("river_xkb_config_v1", 3);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_seat", 5);
    scanner.generate("wl_shm", 1);
    scanner.generate("wp_viewporter", 1);
    scanner.generate("wp_single_pixel_buffer_manager_v1", 1);
    scanner.generate("ext_data_control_manager_v1", 1);

    const wayland = b.createModule(.{ .root_source_file = scanner.result });

    const xkbcommon = b.dependency("xkbcommon", .{}).module("xkbcommon");

    const files = b.addWriteFiles();
    const headers = files.add("headers.h",
        \\#include <linux/input-event-codes.h>
    );
    const input_event_codes = b.addTranslateC(.{
        .root_source_file = headers,
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "wayland", .module = wayland },
        .{ .name = "xkbcommon", .module = xkbcommon },
        .{ .name = "event-codes", .module = input_event_codes.createModule() },
        .{ .name = "build_options", .module = options.createModule() },
    };

    const exe = b.addExecutable(.{
        .name = "delta-wm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });

    exe.root_module.linkSystemLibrary("wayland-client", .{});
    exe.root_module.linkSystemLibrary("xkbcommon", .{});
    b.installArtifact(exe);

    const ctl = b.addExecutable(.{
        .name = "delctl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/delctl.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    ctl.root_module.link_libc = true;
    b.installArtifact(ctl);

    b.installFile("src/util/OFL.txt", "share/licenses/delta/OFL.txt");

    const ctl_step = b.step("ctl", "Build delctl only");
    ctl_step.dependOn(&b.addInstallArtifact(ctl, .{}).step);

    const run_step = b.step("run", "Run delta");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const bench = b.addExecutable(.{
        .name = "delta-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = if (optimize == .debug) .safe else optimize,
            .imports = imports,
        }),
    });
    bench.root_module.linkSystemLibrary("wayland-client", .{});
    bench.root_module.linkSystemLibrary("xkbcommon", .{});

    const bench_run = b.addRunArtifact(bench);
    bench_run.addArg("--config");
    bench_run.addFileArg(b.path("example-config.zon"));
    bench_run.addPassthruArgs();
    const bench_step = b.step("bench", "Run microbenchmarks (zig build bench -- --json F --compare F)");
    bench_step.dependOn(&bench_run.step);

    const test_step = b.step("test", "Run unit tests");
    const tests = b.addTest(.{ .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

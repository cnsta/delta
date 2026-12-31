const std = @import("std");
const wayland = @import("wayland");

const ext = wayland.client.ext;
const river = wayland.client.river;
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const zwlr = wayland.client.zwlr;
const fatal = std.process.fatal;

const cli = @import("cli.zig");
const Config = @import("Config.zig");
const Delta = @import("Delta.zig");
const Loop = @import("Loop.zig");
const OutputHead = @import("OutputHead.zig");
const Libinput = @import("Libinput.zig");
const Keyboard = @import("Keyboard.zig");
const Stats = @import("util/stats.zig");
const spawnorigin = @import("util/spawnorigin.zig");

pub const std_options = @import("log.zig").std_options;

const wm_version = 4;
const wm_version_max = 7;
const xkb_bindings_version = 3;
const layer_shell_version = 1;
const output_manager_version_max = 4;
const input_manager_version_max = 2;
const libinput_config_version_max = 2;
const xkb_config_version_max = 3;

const Globals = struct {
    window_manager: ?*river.WindowManagerV1 = null,
    xkb_bindings: ?*river.XkbBindingsV1 = null,
    layer_shell: ?*river.LayerShellV1 = null,
    compositor: ?*wl.Compositor = null,
    viewporter: ?*wp.Viewporter = null,
    single_pixel: ?*wp.SinglePixelBufferManagerV1 = null,
    shm: ?*wl.Shm = null,
    data_control: ?*ext.DataControlManagerV1 = null,
    wlr_layer_shell: ?*zwlr.LayerShellV1 = null,
    output_manager: ?struct { name: u32, version: u32 } = null,
    input_manager: ?struct { name: u32, version: u32 } = null,
    libinput_config: ?struct { name: u32, version: u32 } = null,
    xkb_config: ?struct { name: u32, version: u32 } = null,
};

const child_environment = [_][2][]const u8{
    .{ "XDG_CURRENT_DESKTOP", "river" },
    .{ "XDG_SESSION_TYPE", "wayland" },
    .{ "MOZ_ENABLE_WAYLAND", "1" },
    .{ "_JAVA_AWT_WM_NONREPARENTING", "1" },
};

test {
    _ = @import("Clipboard.zig");
    _ = @import("ClipboardRead.zig");
    _ = Config;
    _ = Delta;
    _ = Loop;
    _ = @import("Output.zig");
    _ = OutputHead;
    _ = Libinput;
    _ = Keyboard;
    _ = @import("Notice.zig");
    _ = @import("Seat.zig");
    _ = @import("Window.zig");
    _ = @import("Workspace.zig");
    _ = @import("Watcher.zig");
    _ = @import("bench.zig");
    _ = @import("cli.zig");
    _ = @import("delctl.zig");
    _ = @import("log.zig");
    _ = @import("notify.zig");
    _ = @import("overlay.zig");
    _ = @import("spawn.zig");
    _ = @import("util/accel_curve.zig");
    _ = @import("util/animation.zig");
    _ = @import("util/color.zig");
    _ = @import("util/font.zig");
    _ = @import("util/geom.zig");
    _ = @import("util/glob.zig");
    _ = @import("util/list.zig");
    _ = @import("util/seatpick.zig");
    _ = @import("util/spawnorigin.zig");
    _ = @import("util/stats.zig");
    _ = @import("util/string.zig");
    _ = @import("util/syscall.zig");
    _ = @import("layouts/Dwindle.zig");
    _ = @import("layouts/layout.zig");
    _ = @import("layouts/rules.zig");
    _ = @import("ipc/Publisher.zig");
    _ = @import("ipc/Server.zig");
    _ = @import("ipc/handler.zig");
    _ = @import("ipc/protocol.zig");
    _ = @import("ipc/snapshot.zig");
    _ = @import("input/PointerBinding.zig");
    _ = @import("input/XkbBinding.zig");
    _ = @import("input/action.zig");
}

pub fn main(init: std.process.Init) !void {
    Stats.counting = .{ .child = init.gpa };
    const gpa = Stats.counting.allocator();

    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);

    if (cli.parse(args[1..]).exit) |code| std.process.exit(code);

    std.log.info("delta {s} starting", .{cli.version});
    std.log.info("PATH={s}", .{init.environ_map.get("PATH") orelse "<unset>"});

    var child_env = try init.environ_map.clone(gpa);
    var env_owned = true;
    errdefer if (env_owned) child_env.deinit();
    for (child_environment) |pair| try child_env.put(pair[0], pair[1]);
    _ = child_env.swapRemove("NOTIFY_SOCKET");
    _ = child_env.swapRemove(spawnorigin.env_key);

    const config_path = try Config.defaultPath(gpa, init.environ_map);
    defer if (config_path) |path| gpa.free(path);

    // -- FOR NESTED TESTING
    // const config_path = if (init.environ_map.get("DELTA_CONFIG")) |p|
    //     try gpa.dupe(u8, p)
    // else
    //     try Config.defaultPath(gpa, init.environ_map);

    const loaded = try loadConfig(gpa, init.io, config_path);

    const display = try wl.Display.connect(null);
    defer display.disconnect();

    var globals: Globals = .{};
    const registry = try display.getRegistry();
    registry.setListener(*Globals, registryListener, &globals);

    if (display.roundtrip() != .SUCCESS) fatal("Roundtrip failed.", .{});

    const notify_socket = init.environ_map.get("NOTIFY_SOCKET");

    const ipc_path = try socketPath(gpa, init.environ_map);
    defer if (ipc_path) |p| gpa.free(p);
    if (ipc_path) |path| try child_env.put("DELTA_SOCKET", path);

    Delta.init(
        gpa,
        init.io,
        child_env,
        loaded,
        config_path,
        notify_socket,
        ipc_path,
        registry,
        globals.window_manager orelse
            fatal("river_window_manager_v1 not supported by the Wayland server.", .{}),
        globals.xkb_bindings orelse
            fatal("river_xkb_bindings_v1 not supported by the Wayland server.", .{}),
        globals.layer_shell,
        globals.compositor,
        globals.viewporter,
        globals.single_pixel,
    );
    env_owned = false;

    Delta.instance.shm = globals.shm;
    Delta.instance.data_control = globals.data_control;
    Delta.instance.wlr_layer_shell = globals.wlr_layer_shell;
    if (globals.shm == null) std.log.info("wl_shm unavailable; window notices are off", .{});
    if (globals.data_control == null) {
        std.log.info("ext_data_control_manager_v1 unavailable; copies are not confirmed", .{});
    }
    if (globals.wlr_layer_shell == null) {
        std.log.info("zwlr_layer_shell_v1 unavailable; the scratchpad doesn't dim the wallpaper", .{});
    }

    if (globals.output_manager) |global| {
        const manager = try registry.bind(global.name, zwlr.OutputManagerV1, global.version);
        manager.setListener(?*anyopaque, OutputHead.managerListener, null);
        Delta.instance.output_manager = manager;
    } else {
        std.log.info("zwlr_output_manager_v1 unavailable; delctl outputs will lack modes", .{});
    }

    if (globals.input_manager) |global| {
        const manager = try registry.bind(global.name, river.InputManagerV1, global.version);
        manager.setListener(?*anyopaque, Libinput.inputManagerListener, null);
        Delta.instance.input_manager = manager;
    }
    if (globals.libinput_config) |global| {
        const config = try registry.bind(global.name, river.LibinputConfigV1, global.version);
        config.setListener(?*anyopaque, Libinput.configListener, null);
        Delta.instance.libinput_config = config;
    } else {
        std.log.info("river_libinput_config_v1 unavailable; .input.touchpad and .pointer are ignored", .{});
    }
    if (globals.xkb_config) |global| {
        const config = try registry.bind(global.name, river.XkbConfigV1, global.version);
        config.setListener(?*anyopaque, Keyboard.configListener, null);
        Delta.instance.keyboard.config = config;
    } else {
        std.log.info("river_xkb_config_v1 unavailable; .input.keyboard is ignored", .{});
    }

    if (globals.layer_shell == null) {
        std.log.warn("river_layer_shell_v1 unavailable; layer surfaces will be closed", .{});
    }

    var loop = try Loop.init(display);
    defer loop.deinit();

    try loop.run();
    Delta.instance.deinit();

    std.log.info("delta exiting", .{});
}

fn socketPath(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !?[]const u8 {
    const dir = environ.get("XDG_RUNTIME_DIR") orelse {
        std.log.info("no XDG_RUNTIME_DIR, IPC disabled", .{});
        return null;
    };
    const display = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";

    const path = try std.fmt.allocPrint(gpa, "{s}/delta-{s}.sock", .{ dir, display });
    return path;
}

fn loadConfig(gpa: std.mem.Allocator, io: std.Io, path: ?[]const u8) !Config.Loaded {
    const defaults: Config.Loaded = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .config = .{},
    };

    const real_path = path orelse {
        std.log.info("no config path; XDG_CONFIG_HOME and HOME are both unset", .{});
        return defaults;
    };

    var report: ?[]const u8 = null;
    defer if (report) |r| gpa.free(r);

    if (try Config.load(gpa, io, real_path, &report)) |loaded| {
        var unused = defaults;
        unused.deinit();

        std.log.info("loaded {s}", .{real_path});
        return loaded;
    }

    if (report) |message| {
        std.log.err("{s}: {s}", .{ real_path, message });
        std.log.err("using built-in defaults", .{});
    } else {
        std.log.info("no config at {s}, using built-in defaults", .{real_path});
    }

    return defaults;
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, globals: *Globals) void {
    switch (event) {
        .global => |ev| {
            if (std.mem.orderZ(u8, river.WindowManagerV1.interface.name, ev.interface) == .eq) {
                const version = @min(ev.version, wm_version_max);
                std.log.info("river_window_manager_v1 advertised v{d}, binding v{d}", .{
                    ev.version, version,
                });
                if (ev.version < wm_version) {
                    fatal("Expected river wm version to be at least {d}.", .{wm_version});
                }
                const wm_obj = registry.bind(ev.name, river.WindowManagerV1, version) catch
                    fatal("Out of memory.", .{});
                globals.window_manager = wm_obj;

                wm_obj.setListener(?*anyopaque, Delta.listener, null);
            } else if (std.mem.orderZ(u8, river.LayerShellV1.interface.name, ev.interface) == .eq) {
                std.log.info("river_layer_shell_v1 advertised v{d}, binding v{d}", .{
                    ev.version, layer_shell_version,
                });
                if (ev.version >= layer_shell_version) {
                    globals.layer_shell = registry.bind(
                        ev.name,
                        river.LayerShellV1,
                        layer_shell_version,
                    ) catch fatal("Out of memory.", .{});
                }
            } else if (std.mem.orderZ(u8, river.XkbBindingsV1.interface.name, ev.interface) == .eq) {
                std.log.info("river_xkb_bindings_v1 advertised v{d}, binding v{d}", .{
                    ev.version, xkb_bindings_version,
                });
                if (ev.version < xkb_bindings_version) {
                    fatal("Expected river_xkb_bindings_v1 to be at least v{d}.", .{xkb_bindings_version});
                }
                globals.xkb_bindings = registry.bind(
                    ev.name,
                    river.XkbBindingsV1,
                    xkb_bindings_version,
                ) catch fatal("Out of memory.", .{});
            } else if (std.mem.orderZ(u8, zwlr.OutputManagerV1.interface.name, ev.interface) == .eq) {
                const version = @min(ev.version, output_manager_version_max);
                std.log.info("zwlr_output_manager_v1 advertised v{d}, binding v{d}", .{
                    ev.version, version,
                });
                globals.output_manager = .{ .name = ev.name, .version = version };
            } else if (std.mem.orderZ(u8, river.InputManagerV1.interface.name, ev.interface) == .eq) {
                const version = @min(ev.version, input_manager_version_max);
                globals.input_manager = .{ .name = ev.name, .version = version };
            } else if (std.mem.orderZ(u8, river.LibinputConfigV1.interface.name, ev.interface) == .eq) {
                const version = @min(ev.version, libinput_config_version_max);
                std.log.info("river_libinput_config_v1 advertised v{d}, binding v{d}", .{
                    ev.version, version,
                });
                globals.libinput_config = .{ .name = ev.name, .version = version };
            } else if (std.mem.orderZ(u8, river.XkbConfigV1.interface.name, ev.interface) == .eq) {
                const version = @min(ev.version, xkb_config_version_max);
                std.log.info("river_xkb_config_v1 advertised v{d}, binding v{d}", .{
                    ev.version, version,
                });
                globals.xkb_config = .{ .name = ev.name, .version = version };
            } else if (std.mem.orderZ(u8, wl.Compositor.interface.name, ev.interface) == .eq) {
                globals.compositor = registry.bind(ev.name, wl.Compositor, 4) catch
                    fatal("Out of memory.", .{});
            } else if (std.mem.orderZ(u8, wp.Viewporter.interface.name, ev.interface) == .eq) {
                globals.viewporter = registry.bind(ev.name, wp.Viewporter, 1) catch
                    fatal("Out of memory.", .{});
            } else if (std.mem.orderZ(u8, wp.SinglePixelBufferManagerV1.interface.name, ev.interface) == .eq) {
                globals.single_pixel = registry.bind(ev.name, wp.SinglePixelBufferManagerV1, 1) catch
                    fatal("Out of memory.", .{});
            } else if (std.mem.orderZ(u8, wl.Shm.interface.name, ev.interface) == .eq) {
                globals.shm = registry.bind(ev.name, wl.Shm, 1) catch
                    fatal("Out of memory.", .{});
            } else if (std.mem.orderZ(u8, zwlr.LayerShellV1.interface.name, ev.interface) == .eq) {
                globals.wlr_layer_shell = registry.bind(ev.name, zwlr.LayerShellV1, 1) catch
                    fatal("Out of memory.", .{});
            } else if (std.mem.orderZ(u8, ext.DataControlManagerV1.interface.name, ev.interface) == .eq) {
                globals.data_control = registry.bind(ev.name, ext.DataControlManagerV1, 1) catch
                    fatal("Out of memory.", .{});
            }
        },
        else => {},
    }
}

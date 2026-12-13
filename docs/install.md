# Installation

## Building

```sh
zig build
```

Needs Zig 0.17 (the flake's river build needs 0.17.1), `wayland-client`,
`libxkbcommon` and the Linux input headers. This builds `zig-out/bin/delta-wm`;
`zig build ctl` builds [`delctl`](delctl.md).

The binary is `delta-wm` rather than `delta` because `delta` is the git pager on
most systems.

## Running

River 0.5 starts the window manager itself:

```sh
river -c /path/to/delta-wm
```

`delta-wm` takes a few options:

```text
-h, -help          Print this message and exit.
-version           Print the version and exit.
-log-level LEVEL   error, warning, info, or debug.
-log-scopes SPEC   Comma separated, `all` for everything, `~` to
                   subtract. Example: -log-scopes all,~binding
```

## Nix

The flake exposes `packages.delta-wm`, `packages.river` (river from upstream
main with the Vulkan renderer available and two patches),
`overlays.default`, `lib.withDelta` (see [Integrations](integrations.md)) and
`nixosModules.default`.

```nix
{
  inputs.delta.url = "git+https://git.cnst.dev/cnst/delta";

  # in your NixOS configuration
  imports = [ inputs.delta.nixosModules.default ];

  programs.river-delta = {
    enable = true;
    renderer = "vulkan";
  };
}
```

The module sets up a whole systemd user session; see
[NixOS module](nixos.md).

The flake's river carries two patches:

- a wlroots patch so Wine and other X11 apps that read the clipboard only when
  it changes still see Wayland copies;
- a river patch for HDR and 10-bit output (`hdr.outputs`, `renderBitDepth`;
  needs `renderer = "vulkan"`).

## Without NixOS

`contrib/systemd/` has the same session by hand:

- `river-delta.service`: the systemd user unit, into `~/.config/systemd/user/`
  (or `/etc/systemd/user/`);
- `river-delta-init`: river's init script, into `~/.local/bin/` (adjust
  `ExecStart` in the unit if it lives elsewhere);
- `river-delta-session`: the entry point for greetd or a display manager,
  somewhere on `PATH`;
- `river.desktop`: an optional desktop entry for `/usr/share/wayland-sessions/`.

Install paths are also listed at the top of `river-delta.service`. Point greetd
(or your display manager) at `river-delta-session`.

The config file is not generated: write `~/.config/delta/config.zon` by hand
(see [Configuration](config/index.md)). delta reloads it when you save.

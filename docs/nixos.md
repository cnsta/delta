# NixOS module

`nixosModules.default` (import it from the flake, see
[Installation](install.md#nix)) runs river and delta as a systemd user session.
It also sets up an XDG portal, and optionally kanshi, wl-clip-persist, levee and
swayidle.

```nix
programs.river-delta = {
  enable = true;
  renderer = "vulkan";

  outputs = {
    "DP-3" = { width = 2560; height = 1440; refresh = "143.99"; bitDepth = 10; };
    "HDMI-A-1" = { width = 1920; height = 1080; position = { x = 2560; y = 0; }; transform = "270"; };
  };

  clipboard.persist.enable = true;
  levee = { enable = true; idle.enable = true; };
};
```

## Starting the session

`programs.river-delta.sessionScript` (read-only) is the session's entry point.
Hand it to greetd directly, rather than scraping `Exec=` out of a desktop entry:

```nix
services.greetd.settings.initial_session.command =
  config.programs.river-delta.sessionScript;
```

## Updates

A system switch never restarts a running session, since that would kill the
terminal running the switch. The session keeps the old river and delta until
you log out. With `notifyOnUpdate` (on by default) you get a notification when
an update is waiting.

## Options

All options live under `programs.river-delta`.

### Session

`enable`
:   River with a systemd-managed session.

`package`
:   The river package. Default: river from this flake, built with
    `xwayland.enable`.

`renderer`
:   `WLR_RENDERER`: `"gles2"`, `"vulkan"`, `"pixman"` or `null` (wlroots
    chooses, which today means GLES2). delta draws nothing itself, so this picks
    the renderer for everything. `vulkan` needs a wlroots built with it; without
    it river fails at startup with "Cannot create Vulkan renderer: disabled at
    compile-time", which on a real session is a black screen.

`windowManager.name`, `windowManager.package`, `windowManager.command`
:   The binary river runs as its window manager. Default:
    `${package}/bin/delta-wm`. River 0.5 spawns the window manager itself over a
    private socket, so it can't be a separate systemd unit. Swap `command` to
    run another river window manager without touching anything else.

    If it crashes, it is started again after a second and your apps stay open,
    but delta doesn't remember which workspace each window was on. After 5
    failures within a minute it isn't started again; the journal says so.

`notifyOnUpdate`
:   Default `true`. `notify-send` when a switch updates river or the window
    manager (see [Updates](#updates)).

`xwayland.enable`, `xdgAutostart.enable`, `trayTarget.enable`, `portal.enable`
:   All default `true`. Xwayland support, XDG autostart entries via
    `xdg-desktop-autostart.target`, a `tray.target` for StatusNotifier applets,
    and xdg-desktop-portal with the wlr and gtk backends. The portal's Inhibit
    interface is set to `none`, so video players fall back to the idle-inhibit
    protocol.

`path`
:   `PATH` for the compositor and everything it spawns, every spawn binding
    included. systemd unit specifiers (`%h`, `%u`) are expanded. The default
    covers `~/.local/bin`, `/run/wrappers/bin`, the user and system Nix
    profiles, and `/run/current-system/sw/bin`.

`extraPackages`
:   Extra packages to install system-wide alongside river.

`extraSessionCommands`
:   Shell run inside the compositor after the environment is published and
    before river execs the window manager.

`extraImportedVariables`
:   Additional variables to publish to systemd and D-Bus, if they are set in
    the compositor's environment when the init script runs, e.g.
    `["XCURSOR_THEME" "XCURSOR_SIZE"]`.

### Outputs

`outputs.<connector>`
:   Monitors by connector name, at most 6. These generate the kanshi config,
    with one profile for every combination that can be connected at once
    (kanshi needs an exact match). They also set `hdr.outputs` and each output's
    bit depth. Setting any enables kanshi.

    - `enable` (default `true`): a disabled output is turned off whenever it is
      connected.
    - `width`, `height`: the mode's resolution.
    - `refresh`: Hz. A string keeps an exact rate such as `"143.99"`; `null`
      lets kanshi pick the mode's highest.
    - `customMode`: kanshi's `mode --custom`, for a mode the output doesn't
      advertise.
    - `position = { x; y; }`: logical pixels; `null` lets kanshi place it.
    - `scale` (default `1`), `transform` (`"normal"`, `"90"`, `"180"`, `"270"`,
      `"flipped"`, `"flipped-90"`, `"flipped-180"`, `"flipped-270"`).
    - `adaptiveSync`: VRR.
    - `hdr`: adds the output to `hdr.outputs`. HDR always renders at 10 bit.
    - `bitDepth`: `8` (default) or `10`. 10 reduces banding in gradients even
      in SDR.

`kanshi.enable`, `kanshi.package`, `kanshi.config`
:   The kanshi daemon. `config` is generated from `outputs` when those are set.
    Set it yourself to write the kanshi side by hand; when null, kanshi uses its
    default search paths.

`hdr.outputs`
:   Outputs to drive in HDR (BT.2020 primaries, PQ, 10 bit), by connector
    name, or `"*"` for every output that supports it. Outputs whose EDID lacks
    PQ or BT.2020 stay SDR. If the backend rejects the configuration (for
    example, for lack of link bandwidth), river falls back to 8 bit SDR and
    logs a warning. Requires `renderer = "vulkan"`.

`renderBitDepth`
:   `8` (default) or `10`, for every output (`RIVER_RENDER_BIT_DEPTH`). Falls
    back to 8 if the backend rejects it.

### Clipboard

`clipboard.persist.enable`, `.package`, `.extraArgs`
:   wl-clip-persist, so a copy survives its app exiting (Wayland and Xwayland
    apps alike). It reads every clipboard entry into its own memory as soon as
    it is copied. `extraArgs` defaults to `["--clipboard" "regular"]`;
    `"both"` also keeps the primary (middle-click) selection.

### Locking

[levee](levee.md) is a small session locker, packaged alongside delta. Its look
and timing are set in [its own config](levee.md#configuration).

`levee.enable`, `levee.package`
:   Installs levee and registers its PAM service. This alone doesn't lock on
    idle.

`levee.blankOutputs`
:   Default `true`. Wraps levee so it turns every output off with wlopm once its
    fade is black, and back on at the next input, for idle and manual locks
    alike. When that happens is up to levee's own `config.zon`
    ([`.fade`](levee.md#fade)); the wrapper's flags override
    `.fade.on_black`/`.fade.on_wake` there. `levee.wlopmPackage` picks the
    wlopm.

`levee.idle.enable`, `.package`, `.lockTimeout`, `.extraArgs`
:   swayidle, locking via levee after `lockTimeout` seconds of inactivity
    (default 300) and before sleep. `extraArgs` are passed to levee. Needs
    `levee.enable`.

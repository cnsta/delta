# levee

[levee](https://git.cnst.dev/cnst/levee) is a small session locker built
alongside delta. It works on any compositor with the
[protocols it needs](#requirements), and delta works with any other locker.

++esc++, ++ctrl+u++ or ++ctrl+c++ clears the password, and so do 30 seconds
without a key press. Keys that type a control character, such as ++tab++, are
ignored.

## Installation

On NixOS, delta's module installs levee, registers its PAM service and can lock
on idle and before sleep:

```nix
programs.river-delta.levee = {
  enable = true;
  idle.enable = true;
};
```

See [NixOS module › Locking](nixos.md#locking) for these options.

Elsewhere, build it with Zig 0.17, `pkg-config`, `wayland-scanner`,
`wayland-protocols`, `wayland-client`, `libxkbcommon`, `libvpx` and PAM:

```sh
zig build -Doptimize=ReleaseSafe
```

levee checks passwords through a PAM service called `levee`. Install
`pam.d/levee` from the repository as `/etc/pam.d/levee`. It includes
`system-auth`, so change that if your distribution names it differently.

!!! warning

    Without a working PAM service every password is rejected. Test it while you
    can still reach another TTY.

## Locking

`levee` locks the session at once and exits when it is unlocked. To lock on a
key, bind it in delta's [config](config/bindings.md):

```zig
.{ .mods = .{.mod}, .keys = .{"Escape"}, .action = .{ .spawn = .{"levee"} } },
```

With swayidle, use `-fork-on-lock` so it can carry on once the screen is locked:

```sh
swayidle -w timeout 300 'levee -fork-on-lock' before-sleep 'levee -fork-on-lock'
```

If levee crashes, it starts again and takes over the locked session, with
`.background.color` instead of a picture. `levee-guard` is the process that
waits for this.

## Configuration

levee reads `$XDG_CONFIG_HOME/levee/config.zon` (default `~/.config/levee/`)
each time it locks. Every field is optional. A broken file is logged and
ignored, so levee still locks with its defaults.

```zig
.{
    .background = .{ .path = "~/Pictures/wallpaper.mp4" },
    .fade = .{ .end = 180 },
    .clock = .{ .date = "" },
}
```

The repository's `example-config.zon` has every option. Colors are `0xRRGGBB`
integers and times are seconds.

### Background

`.background.path` = unset
:   An image (png, bmp, tga, qoi, jpeg, gif) or a VP8/VP9 `.mp4`. Videos loop,
    and gifs repeat as often as the file says. A gif that would take more than
    256 MiB decoded shows only its first frame. The type is read from the file,
    not its extension. `~/` is your home, and a relative path starts at the
    config file's directory. Unset shows `.background.color` alone.
:   A separate process, `levee-decoder`, decodes the file. If the first picture
    takes longer than 100 ms, the screen locks with `.background.color` and the
    picture follows. If it can't be decoded, or would take more than 2 GiB, the
    color stays.

`.background.mode` = `.fill`
:   `.fill`, `.fit`, `.stretch`, `.center` or `.tile`.

`.background.color` = `0x002b36`
:   Shown behind the image, and on its own without one.

### Colors

`.colors.input` = `0x93a1a1`, `.colors.input_alt` = `0x93a1a1`
:   The typed asterisks alternate between these two on each key.

`.colors.verifying` = `0x93a1a1`
:   The spinning stars while the password is checked.

`.colors.fail` = `0xdc322f`
:   The exclamation marks after a wrong password.

### Clock

The time and date above the password. Both are `strftime` formats in your time
zone (see `man strftime`), and `""` hides a line. The clock updates every
minute, or every second if a format shows seconds. levee's font covers ASCII and
Latin-1, and other characters show as `?`.

`.clock.time` = `"%H:%M"`

`.clock.date` = `"%A %d %B"`

`.clock.color` = `0x93a1a1`

### Fade

The screen fades to black while idle. Any input brings it back and restarts the
count.

`.fade.end` = `20`
:   Idle seconds until the screen is fully black. `0` turns off the fade, and
    `.on_black` with it.

`.fade.duration` = `20`
:   How long the fade lasts, finishing at `.end`, and never longer than it.
    `.end = 180` with `.duration = 20` starts at 160 s. `0` skips the fade: the
    screen goes black at `.end` if `.on_black` is set, and otherwise stays on.

`.fade.on_black` = `.{}`
:   A command to run once the screen is black, such as
    `.{ "wlopm", "--off", "*" }`. It is a program and its arguments, not a shell
    line.

`.fade.on_wake` = `.{}`
:   A command to run at the next input after `.on_black`, or when levee exits,
    such as `.{ "wlopm", "--on", "*" }`.

The NixOS module sets both commands for you as flags, which override these.

### Password

`.ignore_empty_password` = `false`
:   Ignore ++enter++ with nothing typed.

## Command line

Flags override the config.

`-config <path>`
:   Read this file instead.

`-image <path>`, `-mode <mode>`, `-init-color <color>`
:   `.background.path`, `.mode` and `.color`. Colors are written `0xRRGGBB`.

`-input-color`, `-input-alt-color`, `-verifying-color`, `-fail-color`
:   `.colors`. `-input-color` sets both input colors unless `-input-alt-color`
    is given too.

`-clock-time <format>`, `-clock-date <format>`
:   `.clock.time` and `.clock.date`. The clock's color has no flag.

`-fade-end <seconds>`, `-fade-duration <seconds>`
:   `.fade.end` and `.fade.duration`.

`-on-black <command>`, `-on-wake <command>`
:   `.fade.on_black` and `.fade.on_wake`, split on spaces: `-on-black "wlopm
    --off *"`. An empty string clears the command.

`-ignore-empty-password`
:   `.ignore_empty_password = true`.

`-fork-on-lock`
:   Go to the background once the session is locked.

`-ready-fd <fd>`
:   Write a newline to this file descriptor once the session is locked.

`-log-level <level>`
:   `error`, `warning`, `info` or `debug`.

`-h`
:   Print the options and exit.

## Requirements

The compositor must support `ext-session-lock-v1`, `wl_subcompositor`,
`wp_viewporter` and `wp_single_pixel_buffer_manager_v1`, as wlroots compositors
such as river do. The fade and `.on_black` also need `ext-idle-notify-v1`.

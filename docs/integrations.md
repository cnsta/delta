# Integrations

## Bars and launchers

Layer-shell programs work as on any wlroots compositor.
[`.gaps.bar`](config/reference.md#look) sets the gap next to a bar.

Session lockers use a separate protocol, `ext-session-lock-v1`. Any locker that
speaks it works.

## ashell

The flake's `lib.withDelta` adds a delta backend to
[ashell](https://github.com/MalpenZibo/ashell), which enables its workspace
widget:

```nix
environment.systemPackages = [
  (inputs.delta.lib.withDelta pkgs.ashell)
];
```

The backend talks to delta over the same socket as [`delctl`](delctl.md), and is
picked when that socket exists.

## levee

[levee](levee.md) is a small session locker built alongside delta. The NixOS
module [packages it](nixos.md#locking) with its PAM service and can lock through
swayidle.

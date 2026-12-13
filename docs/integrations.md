# Integrations

## Bars, launchers and lock screens

delta supports river's layer shell, so bars, launchers, notification daemons
and lock screens work as on any wlroots compositor. Exclusive layers (bars)
reserve space, and `.gaps.bar` sets the gap next to them (see
[Reference](config/reference.md#look)).

## ashell

The flake's `lib.withDelta` adds a delta backend to
[ashell](https://github.com/MalpenZibo/ashell), which enables its workspace
widget:

```nix
environment.systemPackages = [
  (inputs.delta.lib.withDelta pkgs.ashell)
];
```

The backend talks to delta over the same socket as [`delctl`](delctl.md), and
is picked when that socket exists.

## levee

[levee](https://git.cnst.dev/cnst/levee) is a small session locker built
alongside delta. The NixOS module packages it with its PAM service and can lock
through swayidle; see [NixOS module › Locking](nixos.md#locking).

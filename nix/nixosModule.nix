{
  config,
  lib,
  pkgs,
  leveePackage,
  riverSrc,
  ...
}: let
  inherit
    (lib)
    mkEnableOption
    mkIf
    mkOption
    mkPackageOption
    optionalString
    types
    ;

  cfg = config.programs.river-delta;

  riverPkgs = pkgs.callPackage ./pkgs {inherit riverSrc;};

  systemctl = "${pkgs.systemd}/bin/systemctl";
  dbusUpdate = "${pkgs.dbus}/bin/dbus-update-activation-environment";

  importedVariables =
    [
      "WAYLAND_DISPLAY"
      "XDG_CURRENT_DESKTOP"
      "XDG_SESSION_DESKTOP"
      "XDG_SESSION_TYPE"
      "XDG_RUNTIME_DIR"
      "PATH"
    ]
    ++ lib.optional cfg.xwayland.enable "DISPLAY"
    ++ cfg.extraImportedVariables;

  initScript = pkgs.writeShellScript "river-init" ''
    set -u

    set --
    for var in ${toString importedVariables}; do
      eval "value=\''${$var-}"
      if [ -n "$value" ]; then
        set -- "$@" "$var"
      else
        ${systemctl} --user unset-environment "$var" || true
      fi
    done

    if [ "$#" -gt 0 ]; then
      ${systemctl} --user import-environment "$@"
      ${dbusUpdate} --systemd "$@"
    fi

    ${cfg.extraSessionCommands}

    failures=0
    since=$SECONDS
    while :; do
      ${cfg.windowManager.command} && exit 0
      status=$?

      if [ $((SECONDS - since)) -gt 60 ]; then
        failures=0
        since=$SECONDS
      fi
      failures=$((failures + 1))
      if [ "$failures" -ge 5 ]; then
        echo "river-init: ${cfg.windowManager.name} failed $failures times within a minute (last status $status), giving up" >&2
        exit "$status"
      fi

      echo "river-init: ${cfg.windowManager.name} exited with status $status, restarting it" >&2
      ${pkgs.coreutils}/bin/sleep 1
    done
  '';

  sessionScript = pkgs.writeShellScript "river-session" ''
    set -eu

    if ${systemctl} --user -q is-active river-delta.service; then
      echo "river-session: a river session is already running on this user manager." >&2
      exit 1
    fi

    ${systemctl} --user reset-failed river-delta.service 2>/dev/null || true
    ${systemctl} --user unset-environment WAYLAND_DISPLAY DISPLAY || true

    export XDG_CURRENT_DESKTOP=river
    export XDG_SESSION_DESKTOP=river
    export XDG_SESSION_TYPE=wayland
    ${systemctl} --user import-environment \
      XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_SESSION_TYPE

    exec ${systemctl} --user start --wait river-delta.service
  '';

  sessionPackage = pkgs.writeTextFile {
    name = "river-delta-session";
    destination = "/share/wayland-sessions/river.desktop";
    text = ''
      [Desktop Entry]
      Name=River
      Comment=River compositor with the ${cfg.windowManager.name} window manager
      Exec=${sessionScript}
      Type=Application
      DesktopNames=river
    '';
    derivationArgs.passthru.providedSessions = ["river"];
  };

  # What the running session was started from. A river or delta update changes
  # it, but switch leaves the running session alone (restartIfChanged = false
  # below), so the user activation script compares the two and says so.
  sessionStamp = "${cfg.package} ${initScript}";

  stampScript = pkgs.writeShellScript "river-delta-stamp" ''
    printf '%s\n' ${lib.escapeShellArg sessionStamp} > "$RUNTIME_DIRECTORY/running"
  '';

  updateCheckScript = pkgs.writeShellScript "river-delta-update-check" ''
    # No stamp while the session runs = started by a unit predating it: old too.
    ${systemctl} --user -q is-active river-delta.service || exit 0
    stamp="''${XDG_RUNTIME_DIR:-/run/user/$(${pkgs.coreutils}/bin/id -u)}/river-delta/running"
    [ "$(${pkgs.coreutils}/bin/cat "$stamp" 2>/dev/null)" = ${lib.escapeShellArg sessionStamp} ] && exit 0
    ${pkgs.libnotify}/bin/notify-send -a river-delta -u critical \
      "River/delta updated" \
      "The running session is the previous version. Log out and back in (or reboot) to use the new one."
  '';

  kanshiConfigFile =
    optionalString (cfg.kanshi.config != null)
    " -c ${pkgs.writeText "kanshi-config" cfg.kanshi.config}";

  outputsWhere = pred: lib.attrNames (lib.filterAttrs (_: o: o.enable && pred o) cfg.outputs);

  kanshiOutput = name: let
    o = cfg.outputs.${name};
    mode =
      optionalString o.customMode "--custom "
      + "${toString o.width}x${toString o.height}"
      + optionalString (o.refresh != null) "@${toString o.refresh}Hz";
    body =
      ["mode ${mode}"]
      ++ lib.optional (o.position != null) "position ${toString o.position.x},${toString o.position.y}"
      ++ [
        "scale ${toString o.scale}"
        "transform ${o.transform}"
        "adaptive_sync ${
          if o.adaptiveSync
          then "on"
          else "off"
        }"
      ];
  in
    if o.enable
    then ["  output ${name} {"] ++ map (l: "    " + l) body ++ ["  }"]
    else ["  output ${name} disable"];

  kanshiProfiles = let
    subsets = lib.foldr (x: acc: acc ++ map (s: [x] ++ s) acc) [[]] (lib.attrNames cfg.outputs);
  in
    lib.sort (a: b: lib.length a > lib.length b) (lib.filter (s: s != []) subsets);

  kanshiGenerated =
    lib.concatMapStringsSep "\n\n" (names:
      lib.concatStringsSep "\n" (
        ["profile delta-${lib.concatStringsSep "_" names} {"]
        ++ lib.concatMap kanshiOutput names
        ++ ["}"]
      ))
    kanshiProfiles
    + "\n";

  renderBitDepthEnv =
    if cfg.renderBitDepth == 10
    then "10"
    else lib.concatStringsSep "," (outputsWhere (o: o.bitDepth == 10));

  outputModule = {
    options = {
      enable =
        mkEnableOption ''
          this output. A disabled one is turned off whenever it is connected
        ''
        // {default = true;};

      width = mkOption {
        type = types.ints.positive;
        example = 2560;
        description = "Horizontal resolution of the mode.";
      };

      height = mkOption {
        type = types.ints.positive;
        example = 1440;
        description = "Vertical resolution of the mode.";
      };

      refresh = mkOption {
        type = types.nullOr (types.either types.str types.number);
        default = null;
        example = "143.99";
        description = ''
          Refresh rate in Hz. A string keeps an exact rate such as `"143.99"`.
          Null lets kanshi pick the mode's highest.
        '';
      };

      customMode = mkEnableOption ''
        a custom mode (kanshi's `mode --custom`), for a resolution or refresh
        rate the output does not advertise
      '';

      position = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            x = mkOption {type = types.int;};
            y = mkOption {type = types.int;};
          };
        });
        default = null;
        example = {
          x = 2560;
          y = 0;
        };
        description = "Position in the layout, in logical pixels. Null lets kanshi place it.";
      };

      scale = mkOption {
        type = types.number;
        default = 1;
        example = 1.25;
      };

      transform = mkOption {
        type = types.enum ["normal" "90" "180" "270" "flipped" "flipped-90" "flipped-180" "flipped-270"];
        default = "normal";
        example = "270";
      };

      adaptiveSync = mkEnableOption "adaptive sync (VRR)";

      hdr = mkEnableOption ''
        HDR on this output (adds it to {option}`programs.river-delta.hdr.outputs`).
        HDR always renders at 10 bit, whatever `bitDepth` says
      '';

      bitDepth = mkOption {
        type = types.enum [8 10];
        default = 8;
        description = ''
          Render format bit depth of this output. 10 reduces banding in
          gradients even in SDR. See {option}`programs.river-delta.renderBitDepth`.
        '';
      };
    };
  };

  wlopmBin = "${cfg.levee.wlopmPackage}/bin/wlopm";

  # levee turns the outputs off itself once its fade is black (timing from its
  # config.zon), for manual locks too, so the wrapper is what goes on PATH.
  leveeBin =
    if !cfg.levee.blankOutputs
    then cfg.levee.package
    else
      pkgs.symlinkJoin {
        name = "levee-wrapped";
        paths = [cfg.levee.package];
        nativeBuildInputs = [pkgs.makeWrapper];
        postBuild = ''
          wrapProgram $out/bin/levee \
            --add-flag -on-black --add-flag ${lib.escapeShellArg "${wlopmBin} --off *"} \
            --add-flag -on-wake --add-flag ${lib.escapeShellArg "${wlopmBin} --on *"}
        '';
      };

  leveeLockCmd =
    # -fork-on-lock: swayidle -w waits for every command.
    "${pkgs.coreutils}/bin/sleep 1 && ${leveeBin}/bin/levee -fork-on-lock"
    + optionalString (cfg.levee.idle.extraArgs != [])
    (" " + lib.concatStringsSep " " cfg.levee.idle.extraArgs);

  swayidleConfig = pkgs.writeText "swayidle-config" ''
    timeout ${toString cfg.levee.idle.lockTimeout} '${leveeLockCmd}'
    before-sleep '${leveeLockCmd}'
  '';
in {
  imports = let
    old = name: ["programs" "river-delta" "levee" "idle" name];
    moved = "Set `.fade` in levee's config.zon (~/.config/levee/config.zon) instead; levee now blanks the outputs itself (programs.river-delta.levee.blankOutputs).";
  in [
    (lib.mkRemovedOptionModule (old "blankTimeout") moved)
    (lib.mkRemovedOptionModule (old "fadeDuration") moved)
    (lib.mkRenamedOptionModule (old "wlopmPackage") ["programs" "river-delta" "levee" "wlopmPackage"])
  ];

  options.programs.river-delta = {
    enable = mkEnableOption "the river compositor with a systemd-managed session";

    package = mkOption {
      type = types.package;
      default = riverPkgs.river.override {
        xwaylandSupport = cfg.xwayland.enable;
      };
      defaultText = lib.literalMD "`river` from this flake";
      description = "The river compositor package.";
    };

    renderer = mkOption {
      type = types.nullOr (types.enum ["gles2" "vulkan" "pixman"]);
      default = null;
      example = "vulkan";
      description = ''
        Value for `WLR_RENDERER`. Null lets wlroots choose, which today means
        GLES2.

        A compositor setting, not a window manager one: delta issues no drawing
        commands at all, so every river window manager renders through whatever
        this selects.

        `vulkan` requires wlroots to have been built with it. If it was not,
        river fails at startup with "Cannot create Vulkan renderer: disabled at
        compile-time", which on a real session is a black screen.
      '';
    };

    hdr.outputs = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["DP-3"];
      description = ''
        Outputs to drive in HDR (BT.2020 primaries, PQ transfer function, 10 bit
        render format), by connector name, or `"*"` for every output that
        supports it.

        Outputs whose EDID lacks PQ or BT.2020 stay SDR. If the backend rejects
        the configuration (for example for lack of link bandwidth), river falls
        back to 8 bit SDR and logs a warning.

        Requires `renderer = "vulkan"`.
      '';
    };

    renderBitDepth = mkOption {
      type = types.enum [8 10];
      default = 8;
      description = ''
        Render format bit depth for every output (sets `RIVER_RENDER_BIT_DEPTH`).
        10 reduces banding in gradients even in SDR. HDR outputs always use 10.
        Falls back to 8 if the backend rejects it.
      '';
    };

    outputs = mkOption {
      type = types.attrsOf (types.submodule outputModule);
      default = {};
      example = lib.literalExpression ''
        {
          "DP-3" = { width = 2560; height = 1440; refresh = "143.99"; bitDepth = 10; };
          "HDMI-A-1" = { width = 1920; height = 1080; position = { x = 2560; y = 0; }; transform = "270"; };
        }
      '';
      description = ''
        Monitors by connector name. Generates the kanshi config, with one profile
        for every combination of these outputs that can be connected at once, and
        sets {option}`hdr.outputs` and the per-output bit depth for river.
        At most 6 outputs. Set {option}`kanshi.config` to write the kanshi side
        by hand instead.
      '';
    };

    windowManager = {
      name = mkOption {
        type = types.str;
        default = "delta-wm";
        description = ''
          Name of the window manager binary. `delta-wm` rather than `delta`
          because the latter is the git pager on most systems.
        '';
      };

      package = mkOption {
        type = types.package;
        default = riverPkgs.delta-wm;
        defaultText = lib.literalMD "`delta` from this flake";
        description = ''
          Window manager package. River 0.5 spawns the window manager itself
          over a private socket, so it cannot be a separate systemd unit.
        '';
      };

      command = mkOption {
        type = types.str;
        default = "${cfg.windowManager.package}/bin/${cfg.windowManager.name}";
        defaultText = lib.literalMD "`\${windowManager.package}/bin/\${windowManager.name}`";
        description = ''
          Command the init script runs as the window manager. Swap this out to
          run a different river window manager without touching anything else.

          If it fails, it is started again after a second, until it has failed
          5 times within a minute. Exit status 0 is a deliberate stop.
        '';
      };
    };

    notifyOnUpdate =
      mkEnableOption ''
        a desktop notification (notify-send) when a system switch updates river
        or the window manager. The running session is never restarted by a
        switch; it keeps the old version until you log out
      ''
      // {default = true;};

    xwayland.enable = mkEnableOption "XWayland support" // {default = true;};

    xdgAutostart.enable =
      mkEnableOption "XDG autostart entries via xdg-desktop-autostart.target"
      // {default = true;};

    trayTarget.enable =
      mkEnableOption "a tray.target user target for StatusNotifier applets"
      // {default = true;};

    portal.enable =
      mkEnableOption "xdg-desktop-portal with the wlr and gtk backends"
      // {default = true;};

    kanshi = {
      enable = mkEnableOption "the kanshi output management daemon";

      package = mkPackageOption pkgs "kanshi" {};

      config = mkOption {
        type = types.nullOr types.lines;
        default = null;
        example = ''
          profile "desk" {
            output DP-3 mode 2560x1440@239.970Hz position 0,0 scale 1
          }
        '';
        description = ''
          Contents of the kanshi config file. Generated from {option}`outputs` when
          that is set; when null, kanshi uses its default search paths.
        '';
      };
    };

    clipboard.persist = {
      enable = mkEnableOption ''
        wl-clip-persist, which keeps the clipboard's contents after the app
        that copied them exits (Wayland and Xwayland apps alike). It reads
        every clipboard entry into its own memory as soon as it is copied
      '';

      package = mkPackageOption pkgs "wl-clip-persist" {};

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = ["--clipboard" "regular"];
        example = ["--clipboard" "both"];
        description = ''
          Arguments passed to wl-clip-persist. `--clipboard both` also keeps
          the primary (middle-click) selection.
        '';
      };
    };

    levee = {
      enable = mkEnableOption "the levee screen locker";

      package = mkOption {
        type = types.package;
        default = leveePackage;
        defaultText = lib.literalMD "`levee` from its own sibling flake";
        description = ''
          The levee screen locker package. levee is invoked per-lock by
          whatever idle manager you configure (e.g. swayidle). This option
          only makes the package available and registers its PAM service, it
          does not set up swayidle itself.
        '';
      };

      blankOutputs = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Wrap levee so it turns all outputs off with wlopm once its fade is
          black and back on at the next input, for idle and manual locks
          alike. When is up to levee's config.zon (`.fade.end`, default 20
          idle seconds after locking). The wrapper's flags override
          `.fade.on_black`/`.fade.on_wake` there.
        '';
      };

      wlopmPackage = mkPackageOption pkgs "wlopm" {};

      idle = {
        enable = mkEnableOption ''
          swayidle to lock via levee on inactivity and before sleep (levee's
          config.zon times the fade and blanking)
        '';

        package = mkPackageOption pkgs "swayidle" {};

        lockTimeout = mkOption {
          type = types.ints.positive;
          default = 300;
          description = "Seconds of inactivity before levee locks the session.";
        };

        extraArgs = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["-log-level" "debug"];
          description = "Extra arguments passed to levee when swayidle invokes it.";
        };
      };
    };

    path = mkOption {
      type = types.str;
      default = lib.concatStringsSep ":" [
        "%h/.local/bin"
        "/run/wrappers/bin"
        "%h/.nix-profile/bin"
        "/etc/profiles/per-user/%u/bin"
        "/nix/var/nix/profiles/default/bin"
        "/run/current-system/sw/bin"
      ];
      description = ''
        PATH for the compositor and everything it spawns, including every
        spawn binding. systemd unit specifiers are expanded.
      '';
    };

    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [];
      example = lib.literalExpression "with pkgs; [ fuzzel alacritty ]";
      description = "Extra packages to install system-wide alongside river.";
    };

    extraSessionCommands = mkOption {
      type = types.lines;
      default = "";
      example = "systemctl --user start my-thing.service";
      description = ''
        Shell run inside the compositor after the environment is published and
        before river execs the window manager.
      '';
    };

    extraImportedVariables = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["XCURSOR_THEME" "XCURSOR_SIZE"];
      description = ''
        Additional variables to publish to systemd and D-Bus, if set in the
        compositor's environment when the init script runs.
      '';
    };

    sessionScript = mkOption {
      type = types.path;
      readOnly = true;
      description = ''
        The session entrypoint. Point greetd at this directly instead of
        scraping Exec= out of a desktop entry:

        ```nix
        services.greetd.settings.initial_session.command =
          config.programs.river-delta.sessionScript;
        ```
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.hdr.outputs == [] || cfg.renderer == "vulkan";
        message = ''
          programs.river-delta.hdr.outputs requires
          programs.river-delta.renderer = "vulkan". Other wlroots renderers
          can't convert content to an HDR output's color space.
        '';
      }
      {
        assertion =
          cfg.renderer
          != "vulkan"
          || (cfg.package.passthru.vulkanSupport or true);
        message = ''
          programs.river-delta.renderer = "vulkan" but the configured river
          package was built without the Vulkan renderer. river would fail at
          startup with "Cannot create Vulkan renderer: disabled at
          compile-time", which on a real session means a black screen and no
          way back. Build river with vulkanSupport = true, or leave renderer
          null.
        '';
      }
      {
        assertion = !cfg.levee.idle.enable || cfg.levee.enable;
        message = ''
          programs.river-delta.levee.idle.enable requires
          programs.river-delta.levee.enable, otherwise swayidle would invoke
          a levee binary that isn't installed system-wide and has no PAM
          service registered, so it could never actually authenticate.
        '';
      }
      {
        assertion = lib.length (lib.attrNames cfg.outputs) <= 6;
        message = ''
          programs.river-delta.outputs declares more than 6 outputs, which would
          generate more than 63 kanshi profiles. Write programs.river-delta.kanshi.config
          by hand instead.
        '';
      }
    ];

    programs.river-delta = {
      sessionScript = sessionScript;
      hdr.outputs = outputsWhere (o: o.hdr);
      kanshi = mkIf (cfg.outputs != {}) {
        enable = lib.mkDefault true;
        config = lib.mkDefault kanshiGenerated;
      };
    };

    environment.systemPackages =
      [cfg.package cfg.windowManager.package]
      ++ lib.optional cfg.kanshi.enable cfg.kanshi.package
      ++ lib.optional cfg.levee.enable leveeBin
      ++ cfg.extraPackages;

    security.pam.services.levee = mkIf cfg.levee.enable {};

    # Runs as each user on every switch (nixos-activation.service).
    system.userActivationScripts.river-delta-update-check = mkIf cfg.notifyOnUpdate ''
      ${updateCheckScript} || true
    '';

    programs.xwayland.enable = cfg.xwayland.enable;

    services.graphical-desktop.enable = true;
    services.displayManager.sessionPackages = [sessionPackage];

    systemd.user.services.river-delta = {
      description = "River Wayland compositor session";
      documentation = ["man:river(1)"];
      bindsTo = ["graphical-session.target"];
      before =
        ["graphical-session.target"]
        ++ lib.optional cfg.xdgAutostart.enable "xdg-desktop-autostart.target";
      wants =
        ["graphical-session-pre.target"]
        ++ lib.optional cfg.xdgAutostart.enable "xdg-desktop-autostart.target";
      after = ["graphical-session-pre.target"];
      unitConfig = {
        PropagatesStopTo = ["graphical-session.target"];
      };
      restartIfChanged = false;

      serviceConfig = {
        Type = "notify";
        NotifyAccess = "all";
        RuntimeDirectory = "river-delta";
        ExecStartPre = "${stampScript}";
        ExecStart = "${cfg.package}/bin/river -c ${initScript}";
        Environment =
          ["PATH=${cfg.path}"]
          ++ lib.optional (cfg.renderer != null) "WLR_RENDERER=${cfg.renderer}"
          ++ lib.optional (cfg.hdr.outputs != []) "RIVER_HDR=${lib.concatStringsSep "," cfg.hdr.outputs}"
          ++ lib.optional (renderBitDepthEnv != "") "RIVER_RENDER_BIT_DEPTH=${renderBitDepthEnv}";
        UnsetEnvironment = "WAYLAND_DISPLAY DISPLAY";
        ExecStopPost = "${systemctl} --user unset-environment WAYLAND_DISPLAY DISPLAY XDG_SESSION_TYPE XDG_SESSION_DESKTOP XDG_CURRENT_DESKTOP";
        Restart = "no";
        TimeoutStartSec = "30s";
        TimeoutStopSec = "10s";
        Slice = "session.slice";
        OOMScoreAdjust = -500;
      };
    };

    systemd.user.targets.tray = mkIf cfg.trayTarget.enable {
      description = "System tray";
      requires = ["graphical-session-pre.target"];
      after = ["graphical-session-pre.target"];
      partOf = ["graphical-session.target"];
      wantedBy = ["graphical-session.target"];
    };

    systemd.user.services.swayidle = mkIf cfg.levee.idle.enable {
      description = "Idle manager for Wayland, locking via levee";
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target"];
      wantedBy = ["graphical-session.target"];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${cfg.levee.idle.package}/bin/swayidle -w -C ${swayidleConfig}";
        Restart = "always";
        RestartSec = 1;
        Slice = "session.slice";
        KillMode = "process";
      };
      unitConfig.StartLimitIntervalSec = 0;
    };

    systemd.user.services.kanshi = mkIf cfg.kanshi.enable {
      description = "kanshi output management";
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target"];
      wantedBy = ["graphical-session.target"];
      serviceConfig = {
        ExecStart = "${cfg.kanshi.package}/bin/kanshi${kanshiConfigFile}";
        Restart = "always";

        RestartSec = 1;
        Slice = "session.slice";
      };
      unitConfig.StartLimitIntervalSec = 0;
    };

    systemd.user.services.wl-clip-persist = mkIf cfg.clipboard.persist.enable {
      description = "Keep the clipboard after its source app exits";
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target"];
      wantedBy = ["graphical-session.target"];
      serviceConfig = {
        ExecStart = lib.escapeShellArgs (
          ["${lib.getExe cfg.clipboard.persist.package}"]
          ++ cfg.clipboard.persist.extraArgs
        );
        Restart = "always";
        RestartSec = 1;
        Slice = "session.slice";
      };
      unitConfig.StartLimitIntervalSec = 0;
    };

    xdg.portal = mkIf cfg.portal.enable {
      enable = true;
      xdgOpenUsePortal = true;
      wlr = {
        enable = true;
        settings.screencast = {
          chooser_type = "simple";
          chooser_cmd = "${pkgs.slurp}/bin/slurp -f %o";
        };
      };
      extraPortals = [pkgs.xdg-desktop-portal-gtk];
      config.river = {
        default = lib.mkDefault ["gtk" "wlr"];
        "org.freedesktop.impl.portal.Inhibit" = lib.mkDefault "none";
      };
    };
  };
}

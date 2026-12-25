{
  lib,
  stdenv,
  zig,
  libxkbcommon,
  wayland,
  wayland-protocols,
  wayland-scanner,
  pkg-config,
  installShellFiles,
  linuxHeaders,
  zigDeps,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "delta";
  version = lib.pipe ../../../build.zig.zon [
    builtins.readFile
    (builtins.split ''\.version = "([^"]+)"'')
    (builtins.filter builtins.isList)
    builtins.head
    builtins.head
  ];

  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../build.zig
      ../../../build.zig.zon
      ../../../src
      ../../../protocol
      ../../../contrib
    ];
  };

  deps = zigDeps {
    name = "delta";
    zon = ../../../build.zig.zon;
    lock = ./build.zig.zon.nix;
  };

  nativeBuildInputs = [
    zig
    pkg-config
    wayland-scanner
    wayland-protocols
    installShellFiles
  ];

  buildInputs = [
    libxkbcommon
    wayland
    linuxHeaders
  ];

  zigBuildFlags = [
    "--system"
    "${finalAttrs.deps}"
    "-Doptimize=ReleaseSafe"
  ];

  doCheck = true;

  zigCheckFlags = finalAttrs.zigBuildFlags;

  postInstall = ''
    installShellCompletion --cmd delctl \
      --bash contrib/completion/delctl.bash \
      --fish contrib/completion/delctl.fish \
      --zsh contrib/completion/delctl.zsh
  '';

  meta = {
    homepage = "https://git.cnst.dev/cnst/delta";
    description = "A window manager for river";
    license = [
      lib.licenses.bsd0
      lib.licenses.ofl # the font
    ];
    mainProgram = "delta-wm";
    platforms = lib.platforms.linux;
  };
})

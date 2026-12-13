{
  lib,
  stdenvNoCC,
  zensical,
}:
stdenvNoCC.mkDerivation {
  pname = "delta-docs";
  version = lib.pipe ../../build.zig.zon [
    builtins.readFile
    (builtins.split ''\.version = "([^"]+)"'')
    (builtins.filter builtins.isList)
    builtins.head
    builtins.head
  ];

  src = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../zensical.toml
      ../../docs
    ];
  };

  nativeBuildInputs = [zensical];

  buildPhase = ''
    runHook preBuild
    zensical build --strict
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    cp -r site $out
    runHook postInstall
  '';

  meta = {
    description = "delta's documentation site (docs.cnst.dev/delta)";
    license = lib.licenses.bsd0;
  };
}

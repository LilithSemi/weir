{
  lib,
  stdenv,
  mkShell,
  zig_0_17,
  qemu,
  flakever,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "weir";
  inherit (flakever) version;

  src = lib.cleanSource ../../.;

  zigDeps = zig_0_17.fetchDeps {
    inherit (finalAttrs) src pname version;
    hash = "sha256-Cn8X+O3BLq2YB9Y6VKB9uES/SA3LGt6PYaAgkIlCtew=";
  };

  nativeBuildInputs = [
    zig_0_17
  ];

  postConfigure = ''
    ln -s ${finalAttrs.zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"
  '';

  zigBuildFlags = [
    "-Dversion=${finalAttrs.version}"
  ];

  passthru.shell = mkShell {
    name = "weir-dev-shell";

    packages = [
      zig_0_17
      qemu
    ];
  };
})

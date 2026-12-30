{
  lib,
  stdenv,
  mkShell,
  zig_0_17,
  qemu,
  dtc,
  flakever,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "weir";
  inherit (flakever) version;

  src = lib.cleanSource ../../.;

  zigDeps = zig_0_17.fetchDeps {
    inherit (finalAttrs) src pname version;
    hash = "sha256-6ZzCL7jYV+hzfxM2dUPEeiGKEv13Tz7raEjSHsMl/co=";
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
      dtc
    ];
  };
})

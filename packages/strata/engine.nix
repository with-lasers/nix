{
  lib,
  stdenv,
  cmake,
  ninja,
  ccache,
  rocmPackages,
  src,
  version,
  gfxArch ? "gfx1201",
  portable ? true,
  useCcache ? false,
}: let
  flags = [
    "-DCMAKE_BUILD_TYPE=Release"
    "-DSTRATA_ENABLE_HIP=ON"
    "-DSTRATA_BUILD_TESTS=OFF"
    "-DSTRATA_PORTABLE=${
      if portable
      then "ON"
      else "OFF"
    }"
    "-DCMAKE_HIP_ARCHITECTURES=${gfxArch}"
    "-DCMAKE_HIP_COMPILER=${rocmPackages.clr.hipClangPath}/clang++"
  ];
in
  lib.warnIf (!portable)
  "strata-engine: STRATA_PORTABLE=OFF compiles for this machine's CPU (-march=native); the result dies with an illegal instruction on older CPUs"
  stdenv.mkDerivation {
    pname = "strata-engine";
    inherit version src;
    sourceRoot = "source/engine";
    strictDeps = true;

    nativeBuildInputs =
      [
        cmake
        ninja
        rocmPackages.clr
      ]
      ++ lib.optional useCcache ccache;

    buildInputs = [
      rocmPackages.clr
      rocmPackages.hipblas
      rocmPackages.rocblas
      rocmPackages.hipblaslt
      rocmPackages.rocm-runtime
      rocmPackages.rocm-device-libs
    ];

    cmakeFlags =
      flags
      ++ lib.optionals useCcache [
        "-DCMAKE_C_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_HIP_COMPILER_LAUNCHER=ccache"
      ];

    ninjaFlags = [
      "strata"
      "strata-device"
    ];

    preConfigure = ''
      export ROCM_PATH=${rocmPackages.clr}
      export HIP_PATH=${rocmPackages.clr}
    '';

    installPhase = ''
      runHook preInstall

      install -Dm755 strata $out/bin/strata
      install -Dm755 strata-device $out/bin/strata-device

      runHook postInstall
    '';

    passthru = {
      inherit gfxArch portable;
    };

    meta = {
      description = "Strata inference engine for Qwen3.8-Flash-Next (HIP, ${gfxArch})";
      homepage = "https://github.com/Niko1221/Strata";
      license = lib.licenses.mit;
      platforms = ["x86_64-linux"];
      mainProgram = "strata";
    };
  }

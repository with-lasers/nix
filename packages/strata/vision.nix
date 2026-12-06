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
  hip ? false,
  portable ? true,
  useCcache ? false,
}: let
  name = "strata-vision" + lib.optionalString hip "-hip";

  flags =
    [
      "-DCMAKE_BUILD_TYPE=Release"
      # Same reason as the engine's: OFF means -march=native, and upstream's 0.1.32 reader crashed
      # with an illegal instruction on the CPUs that were not the build machine (#411 #412 #419).
      "-DSTRATA_PORTABLE=${
        if portable
        then "ON"
        else "OFF"
      }"
      "-DSTRATA_VISION_ORACLES=OFF"
    ]
    ++ lib.optionals hip [
      "-DSTRATA_VISION_HIP=ON"
      "-DSTRATA_VISION_HIP_ARCHS=${gfxArch}"
      "-DCMAKE_HIP_COMPILER=${rocmPackages.clr.hipClangPath}/clang++"
    ]
    ++ lib.optionals useCcache [
      "-DCMAKE_C_COMPILER_LAUNCHER=ccache"
      "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
    ]
    ++ lib.optionals (hip && useCcache) ["-DCMAKE_HIP_COMPILER_LAUNCHER=ccache"];
in
  lib.warnIf (!portable)
  "${name}: STRATA_PORTABLE=OFF compiles for this machine's CPU (-march=native); the result dies with an illegal instruction on older CPUs"
  stdenv.mkDerivation {
    pname = name;
    inherit version src;
    sourceRoot = "source/terminal/tools/vision";
    strictDeps = true;

    nativeBuildInputs =
      [
        cmake
        ninja
      ]
      ++ lib.optional (hip || useCcache) ccache
      ++ lib.optional hip rocmPackages.clr;

    buildInputs = lib.optionals hip [
      rocmPackages.clr
      rocmPackages.hipblas
      rocmPackages.rocblas
      rocmPackages.rocm-device-libs
    ];

    cmakeFlags = flags;

    ninjaFlags = ["strata-vision"];

    preConfigure = lib.optionalString hip ''
      export ROCM_PATH=${rocmPackages.clr}
      export HIP_PATH=${rocmPackages.clr}
    '';

    installPhase = ''
      runHook preInstall

      install -Dm755 bin/${name} $out/bin/${name}

      runHook postInstall
    '';

    passthru = {
      inherit gfxArch hip portable;
    };

    meta = {
      description = "Strata picture reader (Qwen3.8-Flash-Next vision tower, ${
        if hip
        then "the AMD GPU via hipBLAS, ${gfxArch}"
        else "the CPU"
      })";
      homepage = "https://github.com/Niko1221/Strata";
      license = lib.licenses.mit;
      platforms = ["x86_64-linux"];
      mainProgram = name;
    };
  }

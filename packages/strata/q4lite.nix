{
  lib,
  stdenv,
  cmake,
  ninja,
  ccache,
  zstd,
  rocmPackages,
  src,
  version,
  gfxArch ? "gfx1201",
  useCcache ? false,
}: let
  # engine/src/q4lite is a CMake project of its own: the q4_lite shape (Qwen4-35B-A3B) compiled into a
  # standalone host, beside the flash_next engine, from the same tree. It links the HIP runtime only.
  flags = [
    "-DCMAKE_BUILD_TYPE=Release"
    "-DQ4LITE_HIP=ON"
    "-DQ4LITE_HIP_ARCH=${gfxArch}"
    "-DCMAKE_HIP_COMPILER=${rocmPackages.clr.hipClangPath}/clang++"
  ];
in
  stdenv.mkDerivation {
    pname = "strata-q4-lite";
    inherit version src;
    sourceRoot = "source/engine/src/q4lite";
    strictDeps = true;

    nativeBuildInputs =
      [
        cmake
        ninja
        rocmPackages.clr
      ]
      ++ lib.optional useCcache ccache;

    buildInputs = [
      zstd
      rocmPackages.clr
    ];

    cmakeFlags =
      flags
      ++ lib.optionals useCcache [
        "-DCMAKE_C_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
        "-DCMAKE_HIP_COMPILER_LAUNCHER=ccache"
      ];

    ninjaFlags = ["strata-q4-lite"];

    preConfigure = ''
      export ROCM_PATH=${rocmPackages.clr}
      export HIP_PATH=${rocmPackages.clr}
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 strata-q4-lite $out/bin/strata-q4-lite
      runHook postInstall
    '';

    passthru = {inherit gfxArch;};

    meta = {
      description = "Qwen4-35B-A3B (.strata) engine for AMD cards (HIP, ${gfxArch})";
      homepage = "https://github.com/Niko1221/Strata";
      license = lib.licenses.mit;
      platforms = ["x86_64-linux"];
      mainProgram = "strata-q4-lite";
    };
  }

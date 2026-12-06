{inputs, ...}: {
  perSystem = {
    lib,
    pkgs,
    system,
    ...
  }: let
    src = inputs.strata;

    versions = pkgs.callPackage ./version.nix {inherit src;};

    # D6: a version regex that misses its line should say so, not build "strata-" silently.
    version = lib.warnIf (versions.cli == "") "strata: no PRODUCT_VERSION line in terminal/strata_cli/__init__.py" versions.cli;
    engineVersion = lib.warnIf (versions.engine == "") "strata: no project version line in engine/CMakeLists.txt" versions.engine;

    # The card these packages are compiled for. A host sets `strata.gfxArch` and the module builds
    # its engine and its GPU picture reader for that one.
    gfxArch = "gfx1201";

    # Portable is not a style choice: STRATA_PORTABLE=OFF hands ggml-cpu -march=native
    # (third_party/strata-ggml/ggml/src/ggml-cpu/CMakeLists.txt:308), so the binary dies with an
    # illegal instruction on any CPU older than the one that compiled it. Upstream shipped exactly
    # that once (terminal/tools/vision/CMakeLists.txt:15-17, #411 #412 #419), so both builds stay ON.
    engine = pkgs.callPackage ./engine.nix {
      inherit src gfxArch;
      version = engineVersion;
    };

    vision = pkgs.callPackage ./vision.nix {
      inherit src version gfxArch;
      hip = false;
    };

    visionHip = pkgs.callPackage ./vision.nix {
      inherit src version gfxArch;
      hip = true;
    };

    # Qwen4-35B-A3B's .strata builds run on the q4_lite shape, a CMake project of its own beside the
    # Flash-Next engine (a different compile of the program, not a flag on this one).
    q4lite = pkgs.callPackage ./q4lite.nix {
      inherit src gfxArch;
      version = engineVersion;
    };

    serve = pkgs.callPackage ./serve.nix {
      inherit src version engine vision visionHip;
    };
  in {
    packages = lib.optionalAttrs (system == "x86_64-linux") {
      strata-engine = engine;
      strata-q4-lite = q4lite;
      strata-vision = vision;
      strata-vision-hip = visionHip;
      strata-serve = serve;
      strata = serve;
      default = serve;
    };
  };
}

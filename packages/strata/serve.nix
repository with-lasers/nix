{
  lib,
  stdenvNoCC,
  makeWrapper,
  python3,
  src,
  version,
  engine,
  vision,
  visionHip,
}: let
  # The imports each entry point needs, kept apart so the downloader does not carry the web stack.
  # server.py: jinja2 (serve/frontend.py), regex (tools/strata_tokenizer.py), psutil, numpy, PIL,
  #   truststore (strata_control/tls.py); pyyaml, requests and tqdm are never imported by it.
  # prefetch.py and the tools it drives (iq_pack, mtp_fetch, mtp_pack, mtp_rt): numpy, regex,
  #   truststore, certifi (the last fallback in strata_control/tls.py).
  # strata.py's preflight wants all of them plus yaml/requests, so the CLI wrapper keeps the full set.
  servePy = python3.withPackages (ps:
    with ps; [
      jinja2
      regex
      numpy
      pillow
      psutil
      truststore
      certifi
    ]);

  prefetchPy = python3.withPackages (ps:
    with ps; [
      numpy
      regex
      truststore
      certifi
    ]);

  cliPy = python3.withPackages (ps:
    with ps; [
      numpy
      jinja2
      regex
      pyyaml
      tqdm
      requests
      pillow
      psutil
      truststore
    ]);

  share = stdenvNoCC.mkDerivation {
    pname = "strata-share";
    inherit version src;
    phases = ["installPhase"];
    installPhase = ''
      mkdir -p $out
      cp -rL ${src}/terminal $out/terminal
      chmod -R u+w $out
      cd $out/terminal

      # The test suites, the benchmark drivers and the reference dumps are not part of a served model.
      rm -rf bench ref tests integrations crates
      # Only setup.py and the top-level tools/*.py modules are imported at run time (strata_control
      # does `from tools.gguf_reader import ...`, tools/strata_mcp.py imports setup.py); the
      # subdirectories are fixture trees, C++ sources and one-off intake scripts.
      rm -rf tools/*/
      find tools serve -name 'test_*.py' -delete
      find tools serve -name '*_test.py' -delete
      rm -f conftest.py tools/conftest.py serve/conftest.py
      rm -f data/settings-register.json
      rm -rf data/quant_quality
      rm -f bin/*.cmd bin/*.ps1

      install -Dm644 ${./prefetch.py} $out/terminal/prefetch.py
    '';
  };
in
  stdenvNoCC.mkDerivation {
    pname = "strata";
    inherit version;
    dontUnpack = true;
    nativeBuildInputs = [makeWrapper];

    installPhase = ''
      runHook preInstall

      mkdir -p $out/bin

      makeWrapper ${servePy}/bin/python $out/bin/strata-serve \
        --add-flags "${share}/terminal/serve/server.py"

      makeWrapper ${prefetchPy}/bin/python $out/bin/strata-prefetch \
        --add-flags "${share}/terminal/prefetch.py" \
        --set STRATA_SHARE "${share}"

      makeWrapper ${cliPy}/bin/python $out/bin/strata \
        --add-flags "${share}/terminal/strata.py"

      runHook postInstall
    '';

    passthru = {
      inherit engine vision visionHip share servePy prefetchPy cliPy;
      py = cliPy;
    };

    meta = {
      description = "Strata local inference server (OpenAI and Anthropic compatible API)";
      homepage = "https://github.com/Niko1221/Strata";
      license = lib.licenses.mit;
      platforms = ["x86_64-linux"];
      mainProgram = "strata-serve";
    };
  }

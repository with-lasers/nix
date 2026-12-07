{
  lib,
  src,
}: let
  # The two version strings upstream carries: the CLI's own and the engine's CMake project.
  # builtins.match anchors the whole line, so each pattern is one complete line.
  firstMatch = pattern: text: let
    hits = lib.map (m: lib.head m) (lib.filter (m: m != null) (map (line: builtins.match pattern line) (lib.splitString "\n" text)));
  in
    if hits == []
    then ""
    else lib.head hits;
in {
  cli = firstMatch "PRODUCT_VERSION = \"([0-9.]+)\"" (builtins.readFile (src + "/terminal/strata_cli/__init__.py"));
  engine = firstMatch "project\\(strata VERSION ([0-9.]+).*" (builtins.readFile (src + "/engine/CMakeLists.txt"));
}

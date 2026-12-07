{
  lib,
  src,
}: let
  # The one source of truth for what can be downloaded: upstream setup.py's own tables, read at eval time.
  # (../strata.nix reads the same checkout for the version, so a pinned tree is already the contract.)
  lines = lib.splitString "\n" (builtins.readFile (src + "/terminal/setup.py"));

  # The text between the first `left` and the next `right`. Regex-free, so no escape rules to remember.
  between = left: right: text: let
    parts = lib.splitString left text;
    rest = lib.head (lib.tail parts);
    out = lib.splitString right rest;
  in
    if lib.length parts < 2
    then null
    else if lib.length out < 2
    then null
    else lib.head out;

  contains = sub: text: lib.length (lib.splitString sub text) > 1;

  # The quoted items inside a fragment, e.g. ("qwen", "coder") -> [qwen coder].
  quoted = seg: let
    parts = lib.splitString "\"" seg;
  in
    map (i: lib.elemAt parts i)
    (lib.filter (i: lib.mod i 2 == 1) (lib.genList (i: i) (lib.length parts)));

  first = pat: s: let
    m = builtins.match pat s;
  in
    if m == null
    then null
    else lib.head m;

  num = seg: builtins.fromJSON (first "([0-9.]+).*" seg);
  # The value of a key: the first number run after `"key": `, wherever the entry ends.
  value = key: text: num (lib.head (lib.drop 1 (lib.splitString "\"${key}\": " text)));
  text_ = key: text: between "\"${key}\": \"" "\"" text;
  orElse = default: v:
    if v == null
    then default
    else v;

  # This nixpkgs lib has findFirst but no findFirstIndex, so find the index through a tagged list.
  indexOf = pred: list: let
    hit = lib.findFirst (x: x.found) null (lib.imap0 (i: v: {
        inherit i;
        found = pred v;
      })
      list);
  in
    if hit == null
    then -1
    else hit.i;

  # The text between a `NAME = {` line and the closing `}` in the first column.
  takeUntil = pred: list: lib.take (indexOf (x: !pred x) list) list;
  blockOf = marker: takeUntil (l: l != "}") (lib.drop (indexOf (l: l == marker) lines + 1) lines);

  # Each `"KEY": {` entry of a block, with all its (possibly wrapped) lines joined into one text.
  blocksOf = marker: let
    block = blockOf marker;
    marks = lib.filter (x: x.key != null) (lib.imap0 (i: l: {
        inherit i;
        key = first "    \"([A-Za-z0-9_-]+)\": \\{.*" l;
      })
      block);
  in
    map (x: {
      inherit (x) key;
      text = lib.concatStringsSep " " (lib.take ((lib.findFirst (y: y.i > x.i) {i = lib.length block;} marks).i - x.i) (lib.drop x.i block));
    })
    marks;

  familiesSupported = ["qwen" "swift" "coder"];
  filesBlock = {
    qwen = "ISTA_FILES";
    swift = "SWIFT_FILES";
    coder = "CODER_FILES";
  };

  # One quant's shard out of a file name: the quant, which shard, how many.
  shardOf = name: let
    m = builtins.match ".*-([A-Za-z0-9_]+)-0000([0-9]+)-of-0000([0-9]+)\\.gguf" name;
  in
    if m == null
    then null
    else {
      quant = lib.head m;
      index = builtins.fromJSON (lib.elemAt m 1);
      total = builtins.fromJSON (lib.elemAt m 2);
    };

  # A pinned file name turned back into a family's `{q}`/`{i}` pattern.
  shardPattern = name: let
    s = shardOf name;
  in
    lib.replaceStrings
    ["-${s.quant}-0000${builtins.toString s.index}-of-"]
    ["-{q}-0000{i}-of-"]
    name;

  # setup.py keeps its pinned files as two-line pairs: the name, then (bytes, sha256).
  filePairs = block: let
    names = lib.filter (n: n != null) (map (first "    \"([^\"]+)\":") block);
    pairs =
      map (m: {
        bytes = builtins.fromJSON (lib.head m);
        sha256 = lib.elemAt m 1;
      })
      (lib.filter (m: m != null) (map (builtins.match " +\\(([0-9]+), \"([0-9a-f]+)\"\\),") block));
  in
    assert lib.length names == lib.length pairs;
      lib.zipListsWith
      (n: p: {
        name = n;
        inherit (p) bytes sha256;
      })
      names
      pairs;

  # setup.py's FAMILIES: the repository, the file pattern, the pack tag, the model name, the expert profile.
  familyBlocks = lib.listToAttrs (map (f: {
    name = f.key;
    value = {
      repo = between "hf(\"" "\")" f.text;
      quantFolder = contains "+ \"{q}/\"" f.text;
      file = text_ "file" f.text;
      tag = text_ "tag" f.text;
      name = text_ "name" f.text;
      profile = orElse "expert-profile.bin" (text_ "profile" f.text);
    };
  }) (blocksOf "FAMILIES = {"));

  # setup.py's MODELS: the RAM a quant needs, its VRAM arena, its download, and which families publish it
  # (absent means the qwen/swift pair, exactly as setup.py treats it).
  quantBlocks = lib.listToAttrs (map (q: {
    name = q.key;
    value = {
      ramGb = value "ram_gb" q.text;
      arenaGb = value "arena_gb" q.text;
      downloadGb = value "download_gb" q.text;
      families = let
        l = quoted (orElse "" (between "\"families\": (" ")" q.text));
      in
        if l == []
        then ["qwen" "swift"]
        else l;
    };
  }) (blocksOf "MODELS = {"));

  # Each family's pinned files: its shards by quant (bytes and sha256) and its picture reader.
  familyFiles = lib.listToAttrs (map (familyName: {
      name = familyName;
      value = let
        entries = filePairs (blockOf (filesBlock.${familyName} + " = {"));
        shards = lib.filter (e: shardOf e.name != null) entries;
        quantNames = lib.unique (map (e: (shardOf e.name).quant) shards);
      in
        assert (lib.all (e: shardPattern e.name == (familyBlocks.${familyName}).file) shards)
        && (lib.all (e: (shardOf e.name).total == 2) shards); {
          revision =
            between "\"${(familyBlocks.${familyName}).repo}\": \"" "\""
            (lib.findFirst (l: lib.hasPrefix "    \"${(familyBlocks.${familyName}).repo}\": \"" l) "" lines);
          quants = lib.listToAttrs (map (quant: {
              name = quant;
              value = lib.listToAttrs (map (s: {
                name = builtins.toString ((shardOf s.name).index);
                value = {
                  inherit (s) bytes sha256;
                  count = (shardOf s.name).total;
                };
              }) (lib.filter (s: (shardOf s.name).quant == quant) shards));
            })
            quantNames);
          mmproj = lib.head (map (e: {
              file = e.name;
              inherit (e) bytes sha256;
            })
            (lib.filter (e: shardOf e.name == null) entries));
        };
    })
    familiesSupported);

  # setup.py's VISION table, spread over two lines.
  visionText = lib.concatStringsSep " " (lib.take 2 (lib.drop (indexOf (l: lib.hasPrefix "VISION = {" l) lines) lines));
  gpu = between "\"gpu\": {" "}" visionText;
  cpu = between "\"cpu\": {" "}" visionText;
  scalar = prefix:
    builtins.fromJSON (first "([0-9.]+).*" (lib.removePrefix prefix
        (lib.findFirst (l: lib.hasPrefix prefix l) "" lines)));

  # ---- Qwen4-35B-A3B: strata_control/qwen4_family.py, its own .strata files and its own engine ----
  q4 = lib.splitString "\n" (builtins.readFile (src + "/terminal/strata_control/qwen4_family.py"));
  q4fit = lib.splitString "\n" (builtins.readFile (src + "/terminal/strata_control/qwen4_fit.py"));
  # `NAME = "text"` on a line of its own (FAMILY, TAG, ARCH, MTP_FILE, ...).
  q4str = name: let
    line = lib.findFirst (l: lib.hasPrefix "${name} = \"" l) "" q4;
  in
    lib.head (lib.splitString "\"" (lib.removePrefix "${name} = \"" line));
  # `NAME = {"KEY": "value", ...}` on one line (MODEL_FILES, PLE_FILES): the quoted words in order come in pairs.
  dictIn = sourceLines: name: let
    parts = lib.splitString "\"" (lib.findFirst (l: lib.hasPrefix "${name} = {" l) "" sourceLines);
    words =
      map (i: lib.elemAt parts i)
      (lib.filter (i: lib.mod i 2 == 1) (lib.genList (i: i) (lib.length parts)));
  in
    lib.listToAttrs (lib.genList (i: {
        name = lib.elemAt words (2 * i);
        value = lib.elemAt words (2 * i + 1);
      })
      (lib.length words / 2));
  q4dict = dictIn q4;
  # a constant of qwen4_fit.py: `NAME = <number>`, trailing comment and all.
  q4num = name:
    builtins.fromJSON (first "([0-9.]+).*"
      (lib.removePrefix "${name} = " (lib.findFirst (l: lib.hasPrefix "${name} = " l) "" q4fit)));
  # `KV_BYTES_PER_TOKEN = {"fp16": 20_480, ...}`: the values are bare numbers, so they are not the quoted
  # words the dicts above are made of.
  q4kv = lib.listToAttrs (map (m: {
      name = lib.elemAt m 0;
      value = pyInt (lib.elemAt m 1);
    })
    (lib.filter (m: m != null)
      (map (builtins.match " *\"([^\"]+)\": ([0-9_]+).*")
        (lib.splitString ","
          (lib.removePrefix "KV_BYTES_PER_TOKEN = {"
            (lib.findFirst (l: lib.hasPrefix "KV_BYTES_PER_TOKEN = {" l) "" q4fit))))));
  # a constant that is a product of numbers (`GDN_STATE_BYTES = 30 * 32 * 128 * 128 * 4`).
  q4product = name:
    lib.foldl' (a: b: a * b) 1
    (map builtins.fromJSON (lib.filter (x: x != "")
      (lib.filter builtins.isString
        (builtins.split "[^0-9]+" (lib.removePrefix "${name} = "
            (lib.findFirst (l: lib.hasPrefix "${name} = " l) "" q4fit))))));
  # Python writes big sizes with `_` separators (11_489_329_152).
  pyInt = s: builtins.fromJSON (lib.replaceStrings ["_"] [""] s);
  # A block of `"name": (bytes, sha256),` lines (FILES, TOKENIZER_FILES).
  q4files = marker:
    lib.listToAttrs (map (m: {
        name = lib.elemAt m 0;
        value = {
          bytes = pyInt (lib.elemAt m 1);
          sha256 = lib.elemAt m 2;
        };
      })
      (lib.filter (m: m != null)
        (map (builtins.match "    \"([^\"]+)\": \\(([0-9_]+), \"([0-9a-f]+)\"\\),")
          (takeUntil (l: l != "}") (lib.drop (indexOf (l: l == marker) q4 + 1) q4)))));
  q4sources = builtins.fromJSON (builtins.readFile (src + "/terminal/data/qwen4-sources.json"));
  q4family = q4str "FAMILY";
in {
  families = lib.listToAttrs (map (familyName: {
      name = familyName;
      value = {
        inherit (familyBlocks.${familyName}) repo quantFolder file tag name profile;
        inherit (familyFiles.${familyName}) revision quants mmproj;
      };
    })
    familiesSupported);

  quants = lib.filterAttrs (_q: v: lib.any (f: lib.elem f familiesSupported) v.families) quantBlocks;

  contexts =
    builtins.fromJSON (lib.removePrefix "CONTEXTS = "
      (lib.findFirst (l: lib.hasPrefix "CONTEXTS = [" l) "" lines));

  vision = {
    gpuMinVramGb = scalar "IMAGES_GPU_ENCODER_MIN_VRAM_GB = ";
    gpuMinVramMiB = builtins.floor (scalar "IMAGES_GPU_ENCODER_MIN_VRAM_GB = " * 1024);
    gpuMaxTokens = value "max_tokens" gpu;
    gpuReserveMiB = value "reserve_mib" gpu;
    cpuMaxTokens = value "max_tokens" cpu;
    cpuReserveMiB = value "reserve_mib" cpu;
    threadsCap = scalar "VISION_THREADS_CAP = ";
  };

  # Qwen4-35B-A3B: one model family, three .strata builds (and the PLE table each one reads beside it),
  # run by the elevation's own q4_lite engine rather than the Flash-Next one.
  qwen4 = {
    family = q4family;
    tag = q4str "TAG";
    arch = q4str "ARCH";
    repo = (lib.head q4sources.sources).base;
    released = q4sources.released;
    builds = q4dict "MODEL_FILES";
    ple = q4dict "PLE_FILES";
    mtp = q4str "MTP_FILE";
    vision = q4str "VISION_FILE";
    loop = q4str "LOOP_FILE";
    files = q4files "FILES = {";
    # the memory numbers of qwen4_fit.py, so the download can say whether the card will hold it
    fit = {
      kvBytesPerToken = q4kv;
      indexerBytesPerToken = q4num "INDEXER_BYTES_PER_TOKEN";
      gdnStateBytes = q4product "GDN_STATE_BYTES";
      workGiB = q4num "WORK_GIB";
    };
    tokenizer = {
      dir = q4str "TOKENIZER_DIR";
      pre = q4str "TOKENIZER_PRE";
      files = q4files "TOKENIZER_FILES = {";
    };
    # a .strata build stops at 512K (qwen4_fit.CONTEXTS_STRATA) until the engine's elastic K/V grows past it
    contexts =
      lib.filter (c: c <= 524288) (builtins.fromJSON (lib.removePrefix "CONTEXTS = "
          (lib.findFirst (l: lib.hasPrefix "CONTEXTS = [" l) "" q4fit)));
    defaultContext =
      builtins.fromJSON (lib.removePrefix "DEFAULT_CONTEXT = "
        (lib.findFirst (l: lib.hasPrefix "DEFAULT_CONTEXT = " l) "" q4fit));
  };
}

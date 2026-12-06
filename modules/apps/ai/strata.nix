{inputs, ...}: {
  imports = [../../../packages/strata/packages.nix];

  flake-file.inputs.strata = {
    url = "github:Niko1221/Strata";
    flake = false;
  };

  flake.nixosModules.strata = {
    config,
    lib,
    namespace,
    pkgs,
    ...
  }: let
    cfg = config.${namespace}.ai.strata;

    # The models, their sizes and hashes, the contexts and the picture reader's limits, read from the
    # pinned checkout at eval time. The options, the assertions and the prefetch script below all come
    # from this one table, so none of them can drift from the source that is actually built.
    # (import, not callPackage: callPackage adds override/__functor to the result, and this plain
    # attrset has to survive builtins.toJSON.)
    table = import ../../../packages/strata/table.nix {
      inherit lib;
      src = inputs.strata;
    };
    tableJson = pkgs.writeText "strata-table.json" (builtins.toJSON table);
    versions = pkgs.callPackage ../../../packages/strata/version.nix {src = inputs.strata;};

    mkEngine = gfxArch:
      pkgs.callPackage ../../../packages/strata/engine.nix {
        src = inputs.strata;
        version = versions.engine;
        inherit gfxArch;
        useCcache = cfg.useCcache;
      };

    mkVision = hip:
      pkgs.callPackage ../../../packages/strata/vision.nix {
        src = inputs.strata;
        version = versions.cli;
        inherit hip;
        gfxArch = cfg.gfxArch;
        useCcache = cfg.useCcache;
      };

    mkQ4 = gfxArch:
      pkgs.callPackage ../../../packages/strata/q4lite.nix {
        src = inputs.strata;
        version = versions.engine;
        inherit gfxArch;
        useCcache = cfg.useCcache;
      };

    sh = v: lib.escapeShellArg v;

    dropNulls = lib.filterAttrs (_: v: v != null);

    samplingFile = pkgs.writeText "strata-sampling.json" (builtins.toJSON cfg.sampling);
    mcpFile = pkgs.writeText "strata-mcp.json" (builtins.toJSON (lib.mapAttrs (_: dropNulls) cfg.mcpServers));

    # The prefetch command line, one shell token per line. Written as a list so a new knob is one
    # entry, not a backslash to place by hand in sixty-four lines of indented string. The first block
    # is shared; what follows is the engine's own: Flash-Next's readers and memory plan, or Qwen4's
    # PLE table, draft sidecar, Loop and K/V format, which that engine has instead.
    prefetchArgs =
      [
        "--table-json ${sh tableJson}"
        "--source-id ${sh (toString inputs.strata)}"
        "--family ${sh cfg.family}"
        "--model ${sh cfg.model}"
        "--context ${toString cfg.context}"
        "--data-dir ${sh cfg.dataDir}"
        "--backend ${cfg.backend}"
        "--parts ${toString cfg.parts}"
        "--emit-config \"$state/config.json\""
        "--engine ${sh prefetchEngine}"
        "--host ${sh cfg.host}"
      ]
      ++ (
        if isQwen4
        then
          [
            "--ple ${cfg.qwen4.ple}"
            "--mtp ${cfg.qwen4.mtp}"
            "--loop ${
              if cfg.qwen4.loop
              then "on"
              else "off"
            }"
            "--kv ${cfg.qwen4.kv}"
            "--effort ${cfg.qwen4.effort}"
          ]
          ++ lib.optional (cfg.qwen4.vramReserveMiB != null) "--vram-reserve ${toString cfg.qwen4.vramReserveMiB}"
        else [
          "--vision ${cfg.vision}"
          "--spec ${toString cfg.spec}"
          "--spec-min-p ${builtins.toJSON cfg.specMinP}"
        ]
      )
      ++ lib.optional (!isQwen4 && cfg.vramReserveMiB != null) "--vram-reserve-mib ${toString cfg.vramReserveMiB}"
      ++ lib.optional (!isQwen4 && cfg.kvResident > 0) "--kv-resident ${toString cfg.kvResident}"
      ++ lib.optional (!isQwen4 && cfg.lowRam != null) "--low-ram ${
        if cfg.lowRam
        then "on"
        else "off"
      }"
      ++ lib.optional (!isQwen4 && cfg.vision != "off") "--vision-exe ${sh "${cfg.visionPackage}/bin/strata-vision"}"
      ++ lib.optional (!isQwen4 && cfg.vision != "off") "--vision-hip-exe ${sh "${cfg.visionHipPackage}/bin/strata-vision-hip"}"
      ++ lib.optional (cfg.parallel != null) "--parallel ${toString cfg.parallel}"
      ++ lib.optional (cfg.hfTokenFile != null) "--hf-token-file /run/credentials/strata-prefetch.service/hf-token"
      ++ lib.optional (cfg.apiKeyFile != null) "--api-key-file /run/credentials/strata-prefetch.service/api-key"
      ++ lib.optional (cfg.gpu != null) "--gpu ${sh cfg.gpu}"
      ++ lib.optional (cfg.sampling != {}) "--sampling-json ${sh samplingFile}"
      ++ lib.optional (cfg.mcpServers != {}) "--mcp-json ${sh mcpFile}"
      ++ lib.optional (cfg.mcpServersFile != null) "--mcp-json ${sh cfg.mcpServersFile}"
      ++ map (arg: "--extra-arg=${sh arg}") cfg.extraEngineArgs;

    shutdownArg =
      lib.optionalString (cfg.shutdownTimeout > 0) " --shutdown-timeout ${toString cfg.shutdownTimeout}";

    isQwen4 = cfg.family == table.qwen4.family;
    prefetchEngine =
      if isQwen4
      then "${cfg.qwen4.enginePackage}/bin/strata-q4-lite"
      else "${cfg.enginePackage}/bin/strata";

    readyFile = "${cfg.stateDir}/ready.json";
  in {
    options.${namespace}.ai.strata = {
      enable = lib.mkEnableOption "Strata, a local OpenAI and Anthropic compatible inference server";

      package = lib.mkOption {
        type = lib.types.package;
        default = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.strata-serve;
        defaultText = lib.literalExpression "inputs.self.packages.\${pkgs.stdenv.hostPlatform.system}.strata-serve";
        description = "The Strata server bundle (the server, the downloader and the shared terminal tree).";
      };

      enginePackage = lib.mkOption {
        type = lib.types.package;
        default = mkEngine cfg.gfxArch;
        defaultText = lib.literalExpression "strata-engine built for \${cfg.gfxArch}";
        description = "The engine binary the server runs; gfxArch decides which card it is compiled for.";
      };

      visionPackage = lib.mkOption {
        type = lib.types.package;
        default = mkVision false;
        defaultText = lib.literalExpression "strata-vision (CPU reader)";
        description = "The CPU picture reader, and the fallback whenever the GPU reader cannot come up.";
      };

      visionHipPackage = lib.mkOption {
        type = lib.types.package;
        default = mkVision true;
        defaultText = lib.literalExpression "strata-vision-hip built for \${cfg.gfxArch}";
        description = "The GPU picture reader, compiled for gfxArch.";
      };

      gfxArch = lib.mkOption {
        type = lib.types.str;
        default = "gfx1201";
        example = "gfx1100";
        description = ''
          The GPU architecture the engine and the GPU picture reader are compiled for (the RX 9070
          and the other RDNA4 cards are gfx1201, the RX 7900 series is gfx1100). A card the binaries
          were not built for boots the engine into "no kernel image is available for execution".
        '';
      };

      useCcache = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Compile the engine and the readers through ccache. It only pays off when the build is not
          sandboxed (nix.settings.sandbox = "relaxed") and CCACHE_DIR survives the build, see
          programs.ccache; inside the default sandbox the cache is empty on every build.
        '';
      };

      family = lib.mkOption {
        type = lib.types.enum (lib.attrNames table.families ++ [table.qwen4.family]);
        default = "swift";
        description = ''
          Which model to serve: swift (Swift 1.5), qwen (the original) or coder (ISTA-DASLab's coding
          version) are the Flash-Next GGUFs; ${table.qwen4.family} is Qwen's 35B-A3B on its own
          .strata engine (Compact, Balanced, Ultra), which fits the 16 GB card as Compact.
        '';
      };

      model = lib.mkOption {
        type = lib.types.enum (lib.attrNames table.quants ++ lib.attrNames table.qwen4.builds);
        default = "IQ2_XS";
        description = ''
          Quantization to download for a Flash-Next family, or the Qwen4 build (Compact, Balanced,
          Ultra). Each family publishes only some of them, and the pair is checked against the same
          table the download uses.
        '';
      };

      context = lib.mkOption {
        type = lib.types.enum (lib.unique (table.contexts ++ table.qwen4.contexts));
        default = 32768;
        description = ''
          Context window in tokens, one of the sizes the model was trained for. A Qwen4 .strata build
          stops at 524288 tokens; larger values are clamped to that.
        '';
      };

      qwen4 = {
        enginePackage = lib.mkOption {
          type = lib.types.package;
          default = mkQ4 cfg.gfxArch;
          defaultText = lib.literalExpression "strata-q4-lite built for \${cfg.gfxArch}";
          description = "The Qwen4-35B-A3B .strata engine (the q4_lite shape); only used when family is Qwen4.";
        };

        ple = lib.mkOption {
          type = lib.types.enum (lib.attrNames table.qwen4.ple);
          default = "Q4";
          description = ''
            Qwen4's PLE n-gram table, the file the engine reads beside the build: Q4 (11.5 GB) or Q8_0
            (21.8 GB, for a PC whose RAM holds it).
          '';
        };

        mtp = lib.mkOption {
          type = lib.types.enum ["auto" "on" "off"];
          default = "auto";
          description = ''
            Qwen4's draft layer (the MTP sidecar): auto lets the engine decide at the start. Either way the server
            starts the engine with --mtp FILE --spec 2, whose weights, scratch and K/V are allocated after the
            experts took the card, out of the VRAM reserve: see qwen4.vramReserveMiB.
          '';
        };

        vramReserveMiB = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = ''
            VRAM the Qwen4 engine keeps free above the experts (--vram-reserve). The draft layer is built out of
            it once the tier has filled the card, so with qwen4.mtp on it has to hold the drafter's weights, its
            scratch and K/V and its copy of the embedding rows; the desktop shares a display card's VRAM too. Null
            leaves the engine's own 640 MiB alone, which it raises to 1000 while the draft layer is on, and that
            ends in "MTP init: cudaMalloc (MTP scratch + KV): out of memory" on a 16 GB card whose experts already
            fill it.
          '';
        };

        loop = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Qwen4's Loop (2 steps, the recurrent-depth adapter): the engine thinks each word twice.
            Slower, closer to the original model; it stands in for the draft layer while it is on.
          '';
        };

        kv = lib.mkOption {
          type = lib.types.enum ["int8" "fp16" "fp8" "k8v4" "q4_0"];
          default = "int8";
          description = "Qwen4's K/V cache format: int8 is 10.5 KiB a token, fp16 20 KiB (the engine's own default).";
        };

        effort = lib.mkOption {
          type = lib.types.enum ["off" "low" "high" "xhigh"];
          default = "high";
          description = "Qwen4's thinking effort, written into the run config as 'effort'.";
        };
      };

      modelsDir = lib.mkOption {
        type = lib.types.str;
        default = "/srv/llm";
        description = "Parent directory for the model data; dataDir defaults to a stratum below it.";
      };

      dataDir = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.modelsDir}/strata";
        description = ''
          Where the model shards, packs and MTP draft layer go. It is created as a
          setgid directory (${cfg.user}:${cfg.modelsGroup}, 2770) so the models group
          can read the files.
        '';
      };

      stateDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/strata";
        description = "Directory for the generated run config, readiness file and downloader marks.";
      };

      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "Listen address; anything but loopback requires apiKeyFile.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8080;
      };

      shutdownTimeout = lib.mkOption {
        type = lib.types.ints.between 0 300;
        default = 45;
        description = ''
          Seconds the server waits for the answers already running before it asks the engine
          to quit. A restart (the downloader rewrote the run config, a switch) then finishes
          them instead of cutting them off and reporting the engine as having died. 0 stops
          at once.
        '';
      };

      apiKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Runtime path to the file holding the API key; the downloader writes it into the run config.
          A string, not a Nix path, so a secret file is not copied into the world-readable store.
        '';
      };

      hfTokenFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Runtime path to a Hugging Face token (only needed for gated repositories); a string, not a Nix path.";
      };

      openFirewall = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };

      gpu = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "HIP device ordinal to use, for example \"0\". Null lets the engine pick the card with the most VRAM.";
      };

      backend = lib.mkOption {
        type = lib.types.enum ["hip" "cuda" "metal" "sycl"];
        default = "hip";
        description = ''
          The engine's backend, written into the generated config. It is how the server learns where to read
          the card (HIP cards come from the amdgpu sysfs files) and how to size its VRAM decisions.
        '';
      };

      user = lib.mkOption {
        type = lib.types.str;
        default = "strata";
        description = "System user that runs the server and the downloader.";
      };

      group = lib.mkOption {
        type = lib.types.str;
        default = "strata";
        description = "Primary group of that user.";
      };

      modelsGroup = lib.mkOption {
        type = lib.types.str;
        default = "models";
        description = "Group that can read the model files.";
      };

      extraGroups = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["video" "render"];
        description = "Extra groups for the service user; the HIP defaults are video and render.";
      };

      deviceAllow = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["char-kfd" "char-drm"];
        description = "systemd DeviceAllow entries for the GPU; the HIP defaults are the KFD and DRM nodes.";
      };

      kernelModules = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["amdgpu"];
        description = "Kernel modules loaded for HIP; other backends can set this to [].";
      };

      enableGraphics = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Set hardware.graphics.enable, which the GPU runtime needs.";
      };

      vision = lib.mkOption {
        type = lib.types.enum ["off" "auto" "cpu" "gpu"];
        default = "auto";
        description = ''
          Picture reading. auto uses the CPU reader below ${toString table.vision.gpuMinVramGb} GB of VRAM
          (this card has 16 GB); gpu and cpu force one, off is text only.
        '';
      };

      parallel = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 8);
        default = null;
        description = "Requests answered at once; null serves one at a time.";
      };

      lowRam = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Map experts from disk instead of keeping them in RAM; null decides from the model's RAM need.";
      };

      kvResident = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 32768;
        description = "Tokens of the KV cache to keep on the card; 0 leaves the engine's own default alone.";
      };

      spec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "Draft tokens the engine verifies per step (--spec).";
      };

      specMinP = lib.mkOption {
        type = lib.types.numbers.between 0.0 1.0;
        default = 0.5;
        description = "The draft's minimum probability (--spec-min-p).";
      };

      vramReserveMiB = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = table.vision.gpuReserveMiB;
        defaultText = lib.literalExpression "table.vision.gpuReserveMiB";
        description = ''
          VRAM kept free for the picture reader when it runs on the card. An explicit --vram-reserve-mib
          in extraEngineArgs takes over.
        '';
      };

      parts = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = ''
          Parallel HTTP ranges per shard. Four is enough to fill most uplinks; the peak disk use is the
          file size plus the largest part.
        '';
      };

      sampling = lib.mkOption {
        type = lib.types.attrsOf lib.types.number;
        default = {};
        example = {
          temperature = 0.7;
          top_k = 40;
        };
        description = ''
          Sent to the server as "sampling": temperature, top_p, top_k, min_p, repetition_penalty,
          frequency_penalty, presence_penalty, penalty_last_n and seed are the keys it reads.
        '';
      };

      mcpServers = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule {
          options = {
            command = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "The program to run for a stdio server.";
            };
            args = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [];
              description = "Its arguments.";
            };
            env = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = {};
              description = "Extra environment.";
            };
            cwd = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Its working directory.";
            };
            url = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "The endpoint of a remote server (instead of command).";
            };
            headers = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = {};
              description = "Headers for a remote server.";
            };
            type = lib.mkOption {
              type = lib.types.nullOr (lib.types.enum ["sse"]);
              default = null;
              description = "\"sse\" for the older event-stream transport.";
            };
          };
        });
        default = {};
        description = ''
          Tool servers, sent to the server as "mcp_servers". A stdio server needs command (and
          optionally args, env, cwd); a remote one needs url (and optionally headers, type).
          The configuration is serialized into the Nix store, so put credentials in
          mcpServersFile instead of env or headers.
        '';
      };

      mcpServersFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Runtime path to a JSON file holding the MCP servers. Use it instead of mcpServers when
          env or headers carry credentials: that keeps them out of the world-readable Nix store.
        '';
      };

      extraEngineArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Extra engine arguments, for example [\"--kv\" \"q4_0\"].";
      };

      extraServiceConfig = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = {};
        description = "Merged into the server unit's serviceConfig (last word wins).";
      };

      extraPrefetchServiceConfig = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = {};
        description = "Merged into the download unit's serviceConfig (last word wins).";
      };

      mockEngine = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Serve a scripted mock instead of the model (tests; no GPU, no download).";
      };

      prefetchOnStart = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Download and prepare missing model files in a unit of its own (resumable), so a
          multi-gigabyte download never blocks activation. The server starts once the
          generated configuration appears.
        '';
      };
    };

    config = lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.host == "127.0.0.1" || cfg.host == "::1" || cfg.apiKeyFile != null;
          message = "${namespace}.ai.strata: exposing the API beyond loopback requires apiKeyFile.";
        }
        {
          assertion = pkgs.stdenv.hostPlatform.isx86_64;
          message = "${namespace}.ai.strata: the engine and the picture readers are built for x86_64-linux only.";
        }
        {
          assertion =
            isQwen4
            || (table.quants ? ${cfg.model} && lib.elem cfg.family table.quants.${cfg.model}.families);
          message =
            if table.quants ? ${cfg.model}
            then "${namespace}.ai.strata: ${cfg.model} is only published for: ${
              lib.concatStringsSep ", " table.quants.${cfg.model}.families
            }."
            else "${namespace}.ai.strata: ${cfg.model} is not a Flash-Next quantization; pick a Qwen4 family or one of: ${
              lib.concatStringsSep ", " (lib.attrNames table.quants)
            }.";
        }
        {
          assertion = isQwen4 || lib.elem cfg.model (lib.attrNames table.families.${cfg.family}.quants);
          message = "${namespace}.ai.strata: the ${cfg.family} family publishes: ${
            lib.concatStringsSep ", " (lib.attrNames table.families.${cfg.family}.quants)
          }.";
        }
        {
          assertion = isQwen4 || lib.elem cfg.context table.contexts;
          message = "${namespace}.ai.strata: ${toString cfg.context} is not a Flash-Next context; choose one of: ${
            lib.concatMapStringsSep ", " toString table.contexts
          }.";
        }
        {
          assertion = !isQwen4 || lib.elem cfg.context table.qwen4.contexts;
          message = "${namespace}.ai.strata: ${toString cfg.context} is not a Qwen4 context; choose one of: ${
            lib.concatMapStringsSep ", " toString table.qwen4.contexts
          }.";
        }
        {
          assertion = !isQwen4 || lib.elem cfg.model (lib.attrNames table.qwen4.builds);
          message = "${namespace}.ai.strata: the Qwen4 family publishes: ${
            lib.concatStringsSep ", " (lib.attrNames table.qwen4.builds)
          }.";
        }
        {
          assertion = !isQwen4 || cfg.backend == "hip";
          message = "${namespace}.ai.strata: Qwen4's engine is built for HIP here; set backend = \"hip\".";
        }
        {
          assertion = isQwen4 || cfg.backend == "hip" || cfg.enginePackage != mkEngine cfg.gfxArch;
          message = "${namespace}.ai.strata: the packaged engine is built for HIP; a non-HIP backend needs enginePackage overridden.";
        }
        {
          assertion = cfg.mcpServers == {} || cfg.mcpServersFile == null;
          message = "${namespace}.ai.strata: set either mcpServers or mcpServersFile, not both.";
        }
        {
          assertion = !cfg.mockEngine || cfg.host == "127.0.0.1" || cfg.host == "::1";
          message = "${namespace}.ai.strata: the mock engine has no authentication; keep it on loopback.";
        }
        {
          assertion = !isQwen4 || cfg.vision == "off";
          message = "${namespace}.ai.strata: the Qwen4 .strata builds have no picture reader on this engine yet; set vision = \"off\".";
        }
        {
          assertion = !cfg.mockEngine || !cfg.prefetchOnStart;
          message = "${namespace}.ai.strata: mockEngine requires prefetchOnStart = false.";
        }
        {
          assertion = !cfg.mockEngine || cfg.vision == "off";
          message = "${namespace}.ai.strata: mockEngine serves text only; set vision = \"off\".";
        }
        {
          assertion = !isQwen4 || !cfg.qwen4.loop || cfg.qwen4.mtp != "on";
          message = "${namespace}.ai.strata: the Loop stands the draft layer down, so qwen4.mtp = \"on\" would be dropped; pick one.";
        }
      ];

      # The Flash-Next engine's knobs are not Qwen4's: its engine takes --vram-reserve, sizes its own expert
      # plan and never packs experts.bin, so these would be dropped without a word.
      warnings =
        lib.optional (isQwen4 && cfg.vramReserveMiB != table.vision.gpuReserveMiB)
        "${namespace}.ai.strata: vramReserveMiB is the Flash-Next engine's --vram-reserve-mib; Qwen4's engine takes qwen4.vramReserveMiB."
        ++ lib.optional (isQwen4 && cfg.lowRam != null)
        "${namespace}.ai.strata: lowRam is the Flash-Next engine's expert arena; Qwen4's engine tiers its experts by itself.";

      boot.kernelModules = lib.mkIf (cfg.backend == "hip") cfg.kernelModules;
      hardware.graphics.enable = lib.mkDefault cfg.enableGraphics;

      users.groups.${cfg.group} = {};
      users.groups.${cfg.modelsGroup} = {};
      users.users.${cfg.user} = {
        isSystemUser = true;
        group = cfg.group;
        extraGroups = [cfg.modelsGroup] ++ cfg.extraGroups;
      };

      systemd.tmpfiles.rules = [
        "d ${cfg.modelsDir} 2770 root ${cfg.modelsGroup} - -"
        "d ${cfg.dataDir} 2770 ${cfg.user} ${cfg.modelsGroup} - -"
        "d ${cfg.stateDir} 0750 ${cfg.user} ${cfg.group} - -"
      ];

      environment.systemPackages = [cfg.package];

      systemd.services.strata = {
        description = "Strata local inference server";
        documentation = ["https://github.com/Niko1221/Strata"];
        wantedBy = ["multi-user.target"];
        wants = ["network-online.target"];
        after = ["network-online.target"];

        environment = lib.optionalAttrs (cfg.gpu != null) {
          HIP_VISIBLE_DEVICES = cfg.gpu;
          ROCR_VISIBLE_DEVICES = cfg.gpu;
        };

        unitConfig = {
          ConditionPathExists =
            lib.mkIf (cfg.prefetchOnStart && !cfg.mockEngine) ["${cfg.stateDir}/config.json"];
        };

        serviceConfig =
          {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            SupplementaryGroups = [cfg.modelsGroup] ++ cfg.extraGroups;
            WorkingDirectory = cfg.stateDir;
            UMask = "0007";
            TimeoutStartSec = "infinity";
            Restart = "on-failure";
            RestartSec = 10;
            # The engine runs in this unit's cgroup. systemd's default ("control-group") SIGTERMs it
            # together with the server, so the server sees its own engine die by signal 15 mid-answer
            # and reports that as a crash. "mixed" signals only the server, which quits the engine
            # over its pipe; whatever is left is SIGKILLed once TimeoutStopSec runs out.
            KillMode = "mixed";
            TimeoutStopSec = toString (cfg.shutdownTimeout + 45);
            # The downloader writes the API key into the run config, so this unit reads no credentials.
            ExecStartPre = ["+${pkgs.coreutils}/bin/rm -f ${readyFile}"];
            ExecStart =
              if cfg.mockEngine
              then "${cfg.package}/bin/strata-serve --engine mock --host ${sh cfg.host} --port ${toString cfg.port} --ready-file ${sh readyFile}${shutdownArg}"
              else "${cfg.package}/bin/strata-serve --engine strata --config ${sh "${cfg.stateDir}/config.json"} --host ${sh cfg.host} --port ${toString cfg.port} --ready-file ${sh readyFile}${shutdownArg}";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            ReadWritePaths = ["-${cfg.dataDir}" "-${cfg.stateDir}"];
            ProtectClock = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectKernelLogs = true;
            ProtectControlGroups = true;
            RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
            RestrictNamespaces = true;
            RestrictRealtime = true;
            RestrictSUIDSGID = true;
            LockPersonality = true;
            # HIP needs exactly two device groups: the compute node and the DRM nodes. "closed", not
            # "strict": strict also drops the pseudo devices (/dev/null, /dev/urandom) that Python opens.
            DevicePolicy = "closed";
            DeviceAllow = cfg.deviceAllow;
            # HIP compiles its kernels into executable memory at load time.
            MemoryDenyWriteExecute = false;
          }
          // cfg.extraServiceConfig;
      };

      systemd.services.strata-prefetch = lib.mkIf (cfg.prefetchOnStart && !cfg.mockEngine) {
        description = "Strata model download and preparation";
        documentation = ["https://github.com/Niko1221/Strata"];
        wantedBy = ["multi-user.target"];
        wants = ["network-online.target"];
        after = ["network-online.target"];

        unitConfig = {
          StartLimitIntervalSec = 600;
          StartLimitBurst = 5;
        };

        serviceConfig =
          {
            Type = "exec";
            User = cfg.user;
            Group = cfg.group;
            SupplementaryGroups = [cfg.modelsGroup] ++ cfg.extraGroups;
            UMask = "0007";
            TimeoutStopSec = 120;
            Restart = "on-failure";
            RestartSec = 60;
            LoadCredential =
              lib.optional (cfg.apiKeyFile != null) "api-key:${cfg.apiKeyFile}"
              ++ lib.optional (cfg.hfTokenFile != null) "hf-token:${cfg.hfTokenFile}";
            ExecStart = pkgs.writeShellScript "strata-prefetch-config" ''
              set -euo pipefail
              state=${sh cfg.stateDir}
              ${cfg.package}/bin/strata-prefetch \
              ${builtins.concatStringsSep " \\\n              " prefetchArgs}
            '';
            # A successful run may have rewritten the config or the prepared assets; restart the server
            # so it picks them up.  try-restart is a no-op when it is not running yet.
            ExecStopPost = "+${pkgs.writeShellScript "strata-prefetch-done" ''
              if [ "$SERVICE_RESULT" = success ]; then
                ${config.systemd.package}/bin/systemctl --no-block try-restart strata.service
              fi
            ''}";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            ReadWritePaths = ["-${cfg.dataDir}" "-${cfg.stateDir}"];
            ProtectClock = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectKernelLogs = true;
            ProtectControlGroups = true;
            RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
            RestrictNamespaces = true;
            RestrictRealtime = true;
            RestrictSUIDSGID = true;
            LockPersonality = true;
            DevicePolicy = "closed";
            DeviceAllow = cfg.deviceAllow;
          }
          // cfg.extraPrefetchServiceConfig;
      };

      systemd.paths.strata-config = lib.mkIf (cfg.prefetchOnStart && !cfg.mockEngine) {
        description = "Start Strata once its model configuration exists";
        wantedBy = ["multi-user.target"];
        pathConfig = {
          PathExists = "${cfg.stateDir}/config.json";
          Unit = "strata.service";
        };
      };

      networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [cfg.port];
    };
  };
}

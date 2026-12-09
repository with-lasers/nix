{inputs, ...}: let
  src = inputs.rusting-strata;

  version = (builtins.fromTOML (builtins.readFile (src + "/Cargo.toml"))).package.version;
in {
  flake-file.inputs.rusting-strata = {
    url = "github:RustingStudio/RustingStrata";
    flake = false;
  };

  perSystem = {
    lib,
    system,
    ...
  }: let
    rustingPkgs = import inputs.nixpkgs {
      inherit system;
      config.allowUnfree = true;
    };
  in {
    packages = lib.optionalAttrs (system == "x86_64-linux") {
      rusting-strata = rustingPkgs.rustPlatform.buildRustPackage {
        pname = "rustingstrata";
        inherit version src;

        cargoLock.lockFile = "${src}/Cargo.lock";

        nativeBuildInputs = [rustingPkgs.pkg-config rustingPkgs.patchelf];
        buildInputs = [rustingPkgs.oniguruma];
        postInstall = ''
          patchelf --add-rpath ${rustingPkgs.lib.makeLibraryPath [rustingPkgs.oniguruma]} $out/bin/rustingstrata
        '';

        postPatch = "rm -rf .cargo";
        RUSTFLAGS = "-C target-cpu=x86-64-v3";

        doCheck = false;

        meta = {
          description = "Pure-Rust GGUF inference engine for MoE models that do not fit in VRAM";
          homepage = "https://github.com/RustingStudio/RustingStrata";
          license = rustingPkgs.lib.licenses.unfree;
          platforms = ["x86_64-linux"];
          mainProgram = "rustingstrata";
        };
      };
    };
  };

  flake.nixosModules.ai = {
    config,
    lib,
    namespace,
    pkgs,
    ...
  }: let
    cfg = config.${namespace}.ai.rusting-strata;

    models = config.${namespace}.ai.models;

    backend = cfg.settings.backend or null;

    backendLibraries = {
      vulkan = [pkgs.vulkan-loader];
      hip = [pkgs.rocmPackages.clr];
      cuda = [pkgs.cudaPackages.cudatoolkit];
    };

    cudaDevices = [
      "char-nvidiactl"
      "char-nvidia-modeset"
      "char-nvidia-uvm"
      "char-nvidia-uvm-tools"
      "char-nvidia0"
    ];

    runtimeLibraries =
      if backend != null && backendLibraries ? ${backend}
      then backendLibraries.${backend}
      else [];

    isValidIpv6 = str: (builtins.tryEval (builtins.deepSeq (lib.network.ipv6.fromString str) true)).success;

    address =
      if isValidIpv6 cfg.host
      then "[${cfg.host}]:${toString cfg.port}"
      else "${cfg.host}:${toString cfg.port}";

    args = lib.cli.toCommandLineGNU {} (
      cfg.settings
      // {
        addr = address;
        "models-dir" = models.dir;
      }
      // lib.optionalAttrs (cfg.model != null) {model = cfg.model;}
    );

    servedPaths =
      [cfg.dataDir cfg.cacheDir models.dir]
      ++ lib.optional (cfg.model != null) cfg.model;

    serve = pkgs.writeShellScript "rusting-strata-serve" ''
      set -euo pipefail
      exec ${cfg.package}/bin/rustingstrata serve ${lib.escapeShellArgs args}
    '';
  in {
    options.${namespace}.ai.rusting-strata = {
      enable = lib.mkEnableOption "RustingStrata, a local OpenAI and Anthropic compatible inference server";

      package = lib.mkOption {
        type = lib.types.package;
        default = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.rusting-strata;
        defaultText = lib.literalExpression "inputs.self.packages.\${pkgs.stdenv.hostPlatform.system}.rusting-strata";
        description = "The rustingstrata binary.";
      };

      model = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/models/model.gguf";
        description = ''
          Runtime path to the GGUF to load at start.
          Null lets a request pick a model from the models folder,
          which is what the chat page and /v1/models offer.
          A string, not a Nix path, so a multi-gigabyte file is not copied into the store.
        '';
      };

      dataDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/rusting-strata";
        description = ''
          XDG_DATA_HOME of the service:
          where chats, projects, usage.json and the default models folder live.
          Added to preservation.preserveAt, so the host has to import a module
          that provides that option, such as the storage module.
        '';
      };

      cacheDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/cache/rusting-strata";
        description = ''
          XDG_CACHE_HOME of the service:
          compiled GPU kernels and the calibration results.
        '';
      };

      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "Address to listen on (--addr).";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8080;
      };

      settings = lib.mkOption {
        type = lib.types.attrsOf (lib.types.oneOf [
          lib.types.bool
          lib.types.int
          lib.types.str
          (lib.types.listOf (lib.types.oneOf [lib.types.int lib.types.str]))
        ]);
        default = {};
        example = {
          gpu = true;
          backend = "vulkan";
          ctx = 32768;
          kv = "q8";
        };
        description = ''
        '';
      };

      openFirewall = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };

      user = lib.mkOption {
        type = lib.types.str;
        default = "rusting-strata";
        description = "System user that runs the server.";
      };

      group = lib.mkOption {
        type = lib.types.str;
        default = "rusting-strata";
        description = "Primary group of that user.";
      };

      extraGroups = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["video" "render"];
        description = "Extra groups for the service user.";
      };

      deviceAllow = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["char-kfd" "char-drm"];
        description = "systemd DeviceAllow entries for the GPU.";
      };

      environmentFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/secrets/rusting-strata.env";
        description = ''
          Runtime file with one KEY=value per line, read by the unit.
          Tokens belong here: the unit environment is readable from the store.
          systemd reads it as root before dropping privileges, so a 0400
          root-owned sops-nix secret under /run/secrets works unchanged.
        '';
      };

      extraEnvironment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {};
        description = "Extra environment for the unit, such as STRATA_PRELOAD.";
      };

      extraServiceConfig = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = {};
        description = "Merged into the unit's serviceConfig (last word wins).";
      };
    };

    config = lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = pkgs.stdenv.hostPlatform.isx86_64;
          message = "${namespace}.ai.rusting-strata: upstream ships and builds the engine for x86_64 only.";
        }
        {
          assertion = backend == null || backendLibraries ? ${backend};
          message = "${namespace}.ai.rusting-strata: settings.backend must be one of ${
            lib.concatStringsSep ", " (lib.attrNames backendLibraries)
          }.";
        }
      ];

      hardware.graphics.enable = lib.mkDefault (cfg.settings.gpu or false);

      users.groups.${cfg.group} = {};
      users.users.${cfg.user} = {
        isSystemUser = true;
        group = cfg.group;
        extraGroups = [models.group] ++ cfg.extraGroups;
      };

      systemd.tmpfiles.rules = [
        "d ${cfg.dataDir} 0750 ${cfg.user} ${cfg.group} - -"
        "d ${cfg.cacheDir} 0750 ${cfg.user} ${cfg.group} - -"
      ];

      preservation.preserveAt = let
        inherit (config.${namespace}.storage) persist;
      in {
        ${persist.mountpoint}.directories = [cfg.dataDir];
      };

      environment.systemPackages = [cfg.package];

      systemd.services.rusting-strata = {
        description = "RustingStrata local inference server";
        documentation = ["https://github.com/RustingStudio/RustingStrata"];
        wantedBy = ["multi-user.target"];
        wants = ["network-online.target"];
        after = ["network-online.target"];

        environment =
          {
            HOME = cfg.dataDir;
            XDG_DATA_HOME = cfg.dataDir;
            XDG_CACHE_HOME = cfg.cacheDir;
            STRATA_NO_UPDATE_CHECK = "1";
          }
          // lib.optionalAttrs (runtimeLibraries != []) {
            LD_LIBRARY_PATH = lib.makeLibraryPath runtimeLibraries;
            XDG_DATA_DIRS = "/run/opengl-driver/share";
          }
          // cfg.extraEnvironment;

        unitConfig = {
          ConditionPathExists = lib.mkIf (cfg.model != null) cfg.model;
        };

        serviceConfig =
          {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            SupplementaryGroups = [models.group] ++ cfg.extraGroups;
            WorkingDirectory = cfg.dataDir;
            UMask = "0007";
            TimeoutStartSec = "infinity";
            TimeoutStopSec = 60;
            Restart = "on-failure";
            RestartSec = 10;
            ExecStart = "${serve}";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = !(lib.any (path: lib.hasPrefix "/home/" path) servedPaths);
            PrivateTmp = true;
            ReadWritePaths = ["-${cfg.dataDir}" "-${cfg.cacheDir}" "-${models.dir}"];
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
            MemoryDenyWriteExecute = false;
            DevicePolicy = "closed";
            DeviceAllow = cfg.deviceAllow ++ lib.optionals (backend == "cuda") cudaDevices;
          }
          // lib.optionalAttrs (cfg.environmentFile != null) {
            EnvironmentFile = cfg.environmentFile;
          }
          // cfg.extraServiceConfig;
      };

      networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [cfg.port];
    };
  };
}

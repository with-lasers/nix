{...}: {
  flake.nixosModules.ai = {
    config,
    lib,
    namespace,
    pkgs,
    username,
    ...
  }: let
    cfg = config.${namespace}.ai.llama-cpp;
  in {
    options.${namespace}.ai.llama-cpp = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable the llama.cpp server (Vulkan).";
      };

      group = lib.mkOption {
        type = lib.types.str;
        default = "models";
        description = "Group that can read the model files.";
      };

      modelsDir = lib.mkOption {
        type = lib.types.str;
        default = "/srv/llm";
        description = "Directory holding the llama.cpp models.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 10666;
        description = "llama.cpp listen port.";
      };

      host = lib.mkOption {
        type = lib.types.str;
        default = "0.0.0.0";
        description = "llama.cpp listen address.";
      };

      openFirewall = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Open the llama.cpp port in the firewall.";
      };
    };

    config = lib.mkIf cfg.enable {
      hardware.graphics.enable = true;

      users.groups.${cfg.group}.members = [username];

      systemd.tmpfiles.rules = [
        "d ${cfg.modelsDir} 2770 root ${cfg.group} - -"
      ];

      environment.systemPackages = [
        (pkgs.writeShellApplication {
          name = "models-reload";
          runtimeInputs = [pkgs.httpie];
          text = ''
            http localhost:${builtins.toString cfg.port}/models reload==1
          '';
        })
      ];

      # Overrides the <services.llama-cpp> options
      systemd.services.llama-cpp.serviceConfig = {
        SupplementaryGroups = [cfg.group];
      };

      # Data is stored in /var/{cache,lib}/llama-cpp
      services.llama-cpp = {
        enable = true;
        package = pkgs.llama-cpp.override {
          vulkanSupport = true;
        };

        inherit (cfg) openFirewall;

        # Docs: https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
        settings = {
          inherit (cfg) port host;
          models-dir = cfg.modelsDir;
          models-max = 1; # Force swapping models
          cache-ram = "-1"; # (default: 8192 MB)
          ctx-size = "0"; # Context size (flags: -c)
          gpu-layers = "all"; # fit everything in VRAM (flags: -ngl / --n-gpu-layers)
        };
      };
    };
  };
}

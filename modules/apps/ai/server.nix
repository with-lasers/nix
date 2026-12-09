{...}: {
  flake.nixosModules.ai = {
    config,
    lib,
    namespace,
    pkgs,
    username,
    ...
  }: let
    models = config.${namespace}.ai.models;

    llama = config.${namespace}.ai.llama-cpp;
  in {
    options.${namespace}.ai = {
      models = {
        dir = lib.mkOption {
          type = lib.types.str;
          default = "/srv/llm";
          description = "Folder the model servers read .gguf files from.";
        };

        group = lib.mkOption {
          type = lib.types.str;
          default = "models";
          description = "Group that can read the model files.";
        };
      };

      llama-cpp = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Enable the llama.cpp server (Vulkan).";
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
    };

    config = lib.mkMerge [
      {
        users.groups.${models.group}.members = [username];

        systemd.tmpfiles.rules = [
          "d ${models.dir} 2770 root ${models.group} - -"
        ];
      }

      (lib.mkIf llama.enable {
        hardware.graphics.enable = true;

        environment.systemPackages = [
          (pkgs.writeShellApplication {
            name = "models-reload";
            runtimeInputs = [pkgs.httpie];
            text = ''
              http localhost:${builtins.toString llama.port}/models reload==1
            '';
          })
        ];

        systemd.services.llama-cpp.serviceConfig = {
          SupplementaryGroups = [models.group];
        };

        services.llama-cpp = {
          enable = true;
          package = pkgs.llama-cpp.override {
            vulkanSupport = true;
          };

          inherit (llama) openFirewall;

          # Docs: https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
          settings = {
            inherit (llama) port host;
            models-dir = models.dir;
            models-max = 1;
            cache-ram = "-1";
            ctx-size = "0";
            gpu-layers = "all";
          };
        };
      })
    ];
  };
}

{...}: {
  flake.nixosModules.ai = {
    config,
    lib,
    namespace,
    username,
    ...
  }: let
    models = config.${namespace}.ai.models;
  in {
    options.${namespace}.ai.models = {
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

    config = {
      users.groups.${models.group}.members = [username];

      systemd.tmpfiles.rules = [
        "d ${models.dir} 2770 root ${models.group} - -"
      ];
    };
  };
}

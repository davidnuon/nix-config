{
  config,
  pkgs,
  ...
}: {
  sops = {
    defaultSopsFile = ./secrets.yaml;
    defaultSopsFormat = "yaml";
    age.sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];

    secrets = {
      "harmonia-secret-key" = {
        owner = "root";
        mode = "0400";
        restartUnits = ["harmonia.service"];
      };

      "nixbot-github-token" = {
        owner = "root";
        mode = "0400";
        restartUnits = ["nixbot.service"];
      };
    };

    templates."nixbot-effects-secrets.json" = {
      owner = "root";
      mode = "0400";
      restartUnits = ["nixbot.service"];
      content = builtins.toJSON {
        github = {
          condition = "isDefaultBranch";
          data = {
            token = config.sops.placeholder."nixbot-github-token";
          };
        };
      };
    };
  };
}

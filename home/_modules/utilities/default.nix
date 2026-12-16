{ lib, config, pkgs, ... }: {
  # The backup tools are built on python3Packages (python311Packages until
  # the fleet moved to NixOS 26.11, where Python 3.11 is no longer cached and
  # parts of its set no longer evaluate). mx-edge still turns them off.
  options.modules.utilities.backupTools.enable =
    lib.mkEnableOption "the backup-list, backup-status and syncoid-list CLIs"
    // { default = true; };

  config = {
    home.packages = with pkgs; [
      curl
      dust
      envsubst
      findutils
      fish
      gum
      jo
      jq
      vim
      wget
    ] ++ lib.optionals config.modules.utilities.backupTools.enable [
      # Custom packaged tools
      backup-list
      backup-status
      syncoid-list
    ];
  };
}

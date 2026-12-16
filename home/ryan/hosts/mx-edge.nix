# The mail relay is a server: shell and git only, no development
# toolchains. (This once also avoided packages its newer NixOS lacked; the
# fleet has since caught up to the same 26.11 release.) Nothing on this host
# is backed up by the backup tools.
{ lib, ... }:
{
  modules.utilities.backupTools.enable = false;
  # Cloud and cluster CLIs (azure-cli, terraform, talosctl, lima). Terraform
  # is unfree, so cache.nixos.org has no build of it.
  modules.infrastructure.enable = false;
  modules.development = {
    enable = lib.mkForce false;
    languages = {
      python.enable = false;
      nodejs.enable = false;
      go.enable = false;
      rust.enable = false;
    };
  };
}

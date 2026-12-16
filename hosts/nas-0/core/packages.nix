# hosts/nas-0/core/packages.nix
#
# System packages for nas-0
# Minimal set appropriate for a NAS/storage server

{ pkgs, ... }:

{
  environment.systemPackages = with pkgs; [
    # Core utilities
    vim
    git
    htop
    tmux

    # Network diagnostics
    curl
    wget
    dig
    tcpdump

    # Storage tools
    smartmontools # SMART monitoring (critical for 28 drives)
    hdparm # Drive parameters
    lsof # Open files
    iotop # I/O monitoring

    # ZFS tools (zfs package is included by boot.zfs)
    sanoid # Snapshot management (service also enabled)

    # NFS debugging
    nfs-utils
  ];

  # command-not-found reads programs.sqlite, which only nixpkgs channel
  # tarballs ship. This flake pulls nixpkgs from GitHub, so with it on the
  # host fails to evaluate ("programs.sqlite does not exist"). Left off.
  programs.command-not-found.enable = false;
}

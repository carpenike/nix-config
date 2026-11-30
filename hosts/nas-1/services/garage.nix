# hosts/nas-1/services/garage.nix
#
# Garage: S3-compatible object store on the backup pool.
#
# The Kubernetes cluster's backups land here first (VolSync restic,
# CloudNativePG Barman Cloud, rclone copies of Stalwart's blobs). Cloudflare
# R2 keeps only a slower offsite copy. See the k8s-gitops repo,
# docs/platform/backups.md.
#
# Layout: single node, replication factor 1. Redundancy comes from the
# RAIDZ1 `backup` pool underneath, not from Garage.
#
# Access: Caddy terminates TLS on this host's own name and proxies to the S3
# API on 127.0.0.1:3900. Path-style addressing only (no root_domain), which
# restic, barman-cloud and rclone all support. Region: "us-east-1".
#
# Data: dataset backup/garage (mountpoint /mnt/backup/garage), metadata and
# blocks both on the pool so one ZFS dataset holds everything Garage needs.
# The RPC secret is generated on first start and kept beside the data; it is
# never in git.
#
# Buckets and keys are created by garage-bootstrap.service (idempotent).
# Secret keys are read with `garage key info <name> --show-secret` and copied
# into 1Password by a person; they are never written to the Nix store.

{ config, lib, pkgs, mylib, ... }:

let
  ids = mylib.serviceUids.garage;
  zfs = "${config.boot.zfs.package}/bin/zfs";
  dataset = "backup/garage";
  root = "/mnt/backup/garage";
  garageBin = lib.getExe config.services.garage.package;

  # Bucket name -> key name. One key per consumer, each limited to its own bucket.
  buckets = {
    volsync = "k8s-volsync";
    cnpg = "k8s-cnpg";
    stalwart = "k8s-stalwart";
  };

  # Soft layout capacity for this node. ZFS quota on the dataset is the hard cap.
  capacity = "4T";
in
{
  users.users.garage = {
    isSystemUser = true;
    inherit (ids) uid;
    group = "garage";
    description = ids.description;
  };
  users.groups.garage.gid = ids.gid;

  # Create the dataset once, cap it, and generate the RPC secret if missing.
  systemd.services.garage-prepare = {
    description = "Prepare Garage dataset and RPC secret";
    wantedBy = [ "multi-user.target" ];
    after = [ "zfs-import.target" "zfs-mount.service" ];
    requires = [ "zfs-mount.service" ];
    before = [ "garage.service" ];
    requiredBy = [ "garage.service" ];
    path = [ pkgs.openssl pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      if ! ${zfs} list -H ${dataset} >/dev/null 2>&1; then
        ${zfs} create -o quota=${capacity} -o atime=off -o recordsize=1M ${dataset}
      fi
      install -d -m 0750 -o garage -g garage ${root} ${root}/meta ${root}/data ${root}/snapshots
      if [ ! -s ${root}/rpc_secret ]; then
        umask 077
        openssl rand -hex 32 > ${root}/rpc_secret
      fi
      chown garage:garage ${root}/rpc_secret
      chmod 0600 ${root}/rpc_secret
    '';
  };

  services.garage = {
    enable = true;
    package = pkgs.garage_2;
    settings = {
      metadata_dir = "${root}/meta";
      data_dir = "${root}/data";
      metadata_snapshots_dir = "${root}/snapshots";
      # LMDB snapshot of the metadata, so a damaged DB can be rolled back.
      metadata_auto_snapshot_interval = "6h";
      db_engine = "lmdb";
      replication_factor = 1;
      rpc_bind_addr = "127.0.0.1:3901";
      rpc_public_addr = "127.0.0.1:3901";
      rpc_secret_file = "${root}/rpc_secret";
      s3_api = {
        # us-east-1 so clients that sign with the AWS default region work
        # without extra settings.
        s3_region = "us-east-1";
        api_bind_addr = "127.0.0.1:3900";
      };
      # Metrics only, on loopback. No admin token: the admin API's write
      # endpoints stay disabled and administration goes through the CLI.
      admin.api_bind_addr = "127.0.0.1:3903";
    };
  };

  systemd.services.garage.serviceConfig = {
    DynamicUser = lib.mkForce false;
    User = "garage";
    Group = "garage";
    ReadWritePaths = [ root ];
  };

  # Assign the node layout once, then make sure every bucket and key exists.
  systemd.services.garage-bootstrap = {
    description = "Create Garage layout, buckets and keys";
    wantedBy = [ "multi-user.target" ];
    after = [ "garage.service" ];
    requires = [ "garage.service" ];
    path = [ pkgs.coreutils pkgs.gnugrep pkgs.gawk ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "garage";
      Group = "garage";
    };
    script = ''
      set -euo pipefail
      g() { ${garageBin} -c /etc/garage.toml "$@"; }

      for _ in $(seq 1 30); do
        g status >/dev/null 2>&1 && break
        sleep 2
      done

      node=$(g node id -q | cut -d@ -f1)
      if ! g layout show 2>/dev/null | grep -q "''${node:0:16}"; then
        g layout assign -z nas-1 -c ${capacity} "$node" >/dev/null
        version=$(g layout show | awk '/apply --version/ {print $NF}' | tail -1)
        g layout apply --version "$version"
      fi

      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (bucket: key: ''
        # Output goes to /dev/null: `key create` prints the secret key, and
        # this unit's stdout is the journal.
        g bucket info ${bucket} >/dev/null 2>&1 || g bucket create ${bucket} >/dev/null
        g key info ${key} >/dev/null 2>&1 || g key create ${key} >/dev/null
        g bucket allow --read --write ${bucket} --key ${key} >/dev/null
        echo "bucket ${bucket}: key ${key} has read/write"
      '') buckets)}
    '';
  };

  modules.services.caddy.virtualHosts.garage = {
    enable = true;
    hostName = "${config.networking.hostName}.${config.networking.domain}";
    backend = {
      scheme = "http";
      host = "127.0.0.1";
      port = 3900;
    };
  };
}

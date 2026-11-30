# hosts/forge/services/teslamate.nix
#
# Host-specific configuration for TeslaMate on 'forge'.
# TeslaMate is a Tesla vehicle data logger and visualization tool.
#
# MOVED TO THE K8S CLUSTER (carpenike/k8s-gitops docs/apps/teslamate.md).
# Merge this only after that cutover: Forge's podman-teslamate stopped and
# blocked, the `teslamate` database dumped and restored into the cluster's
# postgres17 with matching row counts and newest records, the cluster pod
# logging new positions, and teslamate.<domain> pointed at the cluster. The
# container, its Caddy vhost, the EMQX user contribution (moot: Forge's
# EMQX is off) and the service-down alert go with `enable = false`. The
# settings below stay as the record of what Forge ran and for rollback.
#
# What is kept for the rollback week:
#   - The `teslamate` database and the `teslamate` / `teslamate_grafana`
#     roles in Forge's PostgreSQL. Nothing to declare: the provisioner
#     (modules/nixos/services/postgresql/databases.nix) only creates and
#     grants and never drops a database or role, and pgBackRest (stanza
#     main) keeps backing it up with everything else. This is the copy that
#     matters: years of drive history. Drop it in a follow-up after the
#     rollback week, not here.
#   - The dataset (empty: TeslaMate keeps everything in Postgres), with the
#     same sanoid and Restic job names, so the backup-guard counts do not
#     move (the block at the end, gated on the service being off, as
#     services/grocy.nix does).
#
# Rollback: scale the cluster's teslamate to 0 first (two loggers must never
# poll the car at once), then set enable back to true and put
# "podman-teslamate" back in core/systemd-restart-policy.nix, and point
# teslamate.<domain> back at Forge. The sops secrets come back with
# enable. After days in the cluster, copy the cluster database back first
# (docs/apps/teslamate.md, Rollback), or Forge has a gap.
#
# After TeslaMate leaves, the last Forge-hosted client of
# mqtt-forward-cluster (services/emqx.nix) is gone; the cluster Scrypted's
# mqtt-forward sidecar still dials Forge's :1883. The relay stays.

{ config, lib, ... }:
let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };
  inherit (config.networking) domain;
  serviceEnabled = config.modules.services.teslamate.enable or false;
  serviceDomain = "teslamate.${domain}";
  dataset = "tank/services/teslamate";
  dataDir = "/var/lib/teslamate";
in
{
  config = lib.mkMerge [
    {
      modules.services.teslamate = {
        enable = false;
        dataDir = dataDir;
        datasetPath = dataset;
        # renovate: depName=teslamate/teslamate datasource=docker
        # v4.0.0+ fixes Owner API 403s after Tesla moved owner-api behind the
        # Fleet API ingress (requires HTTP/2 + TLS 1.3). See teslamate v4.0.0/v4.0.1
        # release notes. Avoids needing a Fleet API / MyTeslaMate migration.
        image = "teslamate/teslamate:4.4.0@sha256:c85b3d447502683ed7bf12fb478e0dae9a985fe975ac22cccb64faeb4c4a5d31";
        encryptionKeyFile = config.sops.secrets."teslamate/encryption_key".path;

        database = {
          passwordFile = config.sops.secrets."teslamate/database_password".path;
          host = "host.containers.internal";
          manageDatabase = true;
          localInstance = true;
          schemaMigrations = {
            ensureTable = true;
            columnType = "bigint";
            insertedAtColumn = {
              columnType = "timestamp without time zone";
              defaultValue = "timezone('UTC', now())";
            };
            entries = [ "20240929084639" ];
          };
        };

        mqtt = {
          enable = true;
          host = "host.containers.internal";
          passwordFile = config.sops.secrets."teslamate/mqtt_password".path;
          aclTopics = [ "teslamate/#" ];
        };

        reverseProxy = {
          enable = true;
          hostName = serviceDomain;
          backend = {
            host = "127.0.0.1";
            port = 4000;
          };
          caddySecurity = {
            enable = true;
            portal = "pocketid";
            policy = "admins";
            claimRoles = [
              {
                claim = "groups";
                value = "admins";
                role = "admins";
              }
            ];
          };
        };

        # Resource limits - 7d peak (198M) × 2.5 = 495M, using 512M
        resources = {
          memory = "512M";
          memoryReservation = "256M";
          cpus = "0.5";
        };

        backup = forgeDefaults.mkBackupWithTags "teslamate" [ "teslamate" "telemetry" "forge" ];

        preseed = forgeDefaults.mkPreseed [ "syncoid" "local" ];

        notifications.enable = true;

        # Grafana integration with dedicated read-only user for security
        grafanaIntegration = {
          # Off since 2026-11-08: Grafana runs on the k8s cluster, and this
          # only wires a datasource and dashboards into a LOCAL Grafana (the
          # module asserts one exists). The read-only `teslamate_grafana`
          # role is still provisioned: that follows `user` below, not enable.
          enable = false;
          user = "teslamate_grafana";
          passwordFile = config.sops.secrets."teslamate/grafana_password".path;
          host = "127.0.0.1"; # Grafana connects directly to PostgreSQL on localhost
        };
      };
    }

    (lib.mkIf serviceEnabled {
      modules.storage.datasets.services.teslamate.protection = {
        class = "ephemeral";
        objectives = {
          onsiteRpoSeconds = null;
          offsiteRpoSeconds = null;
          rtoSeconds = null;
        };
        requiredTiers = [ ];
        consistency = "crash-consistent";
        validator = null;
        allowEmptyBootstrap = true;
        mechanism = {
          name = "none";
          reason = "Vehicle telemetry and application records live in PostgreSQL; the local dataset is an empty runtime workspace.";
        };
      };

      # Dataset replication (sanoid contribution)
      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset "teslamate";

      # Service availability alert
      modules.alerting.rules."teslamate-service-down" =
        forgeDefaults.mkServiceDownAlert "teslamate" "TeslaMate" "Tesla vehicle telemetry";
    })

    # Retention while TeslaMate runs in the cluster: the same dataset,
    # sanoid/syncoid and Restic job (`service-teslamate`, the name backup
    # discovery gave it) as when it ran here. The module no longer creates
    # the user, so it is declared here; its uid comes back from
    # /var/lib/nixos/uid-map, as it always did.
    (lib.mkIf (!serviceEnabled) {
      users.users.teslamate = {
        isSystemUser = true;
        group = "teslamate";
        description = "TeslaMate service account (moved to k8s; data owner)";
      };
      users.groups.teslamate = { };

      modules.storage.datasets.services.teslamate = {
        mountpoint = dataDir;
        recordsize = "16K";
        compression = "zstd";
        owner = "teslamate";
        group = "teslamate";
        mode = "0750";
        protection = {
          class = "ephemeral";
          objectives = {
            onsiteRpoSeconds = null;
            offsiteRpoSeconds = null;
            rtoSeconds = null;
          };
          requiredTiers = [ ];
          consistency = "crash-consistent";
          validator = null;
          allowEmptyBootstrap = true;
          mechanism = {
            name = "none";
            reason = "TeslaMate moved to the k8s cluster; its data is the teslamate database (kept in Forge's PostgreSQL for the rollback week). This dataset is an empty runtime workspace.";
          };
        };
      };

      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset "teslamate";

      modules.services.backup.restic.jobs.service-teslamate = {
        enable = true;
        repository = forgeDefaults.backup.repository;
        paths = [ dataDir ];
        tags = [ "teslamate" "telemetry" "forge" ];
        excludePatterns = config.modules.services.backup.serviceDiscovery.globalExcludes;
        frequency = "daily";
        useSnapshots = true;
        zfsDataset = dataset;
      };
    })

  ];
}

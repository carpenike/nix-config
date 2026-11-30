# hosts/forge/services/esphome.nix
#
# ESPHome dashboard and firmware builder for the ESP8266/ESP32 devices on
# VLAN 30.
#
# MOVED TO THE K8S CLUSTER (carpenike/k8s-gitops ADR 0020,
# docs/apps/esphome.md). Merge this only at that cutover: Forge's container
# stopped, /var/lib/esphome copied into the cluster volume, and
# esphome.<domain> pointed at the cluster. The container, its Caddy vhost
# (and with it the DNS name), the sops secrets.yaml sync and the
# service-down alert go with the service. The settings below stay as the
# record of what Forge ran and for rollback.
#
# Home Assistant talks to the devices over the native API, not through the
# dashboard, so the dashboard being down only stops edits and OTA builds.
#
# What stays on Forge (monitoring): the Gatus checks on the two freezer
# nodes and the esphome-fleet-metrics collector with its alerts. The
# collector reads the device inventory from the dashboard's /devices, which
# is the cluster's Forge-only LoadBalancer 10.45.10.34:6052 once the service
# is off here (k8s-gitops kubernetes/apps/home-automation/esphome/app/
# service-forge.yaml admits only 10.20.0.30).
#
# The dataset is kept as the rollback copy, still snapshotted, replicated and
# backed up under the same names (the block at the end, gated on the service
# being off), as services/zigbee2mqtt.nix does. Only the `automated-restore`
# tier is dropped: it is the preseed unit, which has no container left to
# precede. Delete that block after the rollback week.
#
# Rollback: scale the cluster's esphome to 0 first, then set
# modules.services.esphome.enable back to true and put esphome back in
# failClosedUnits in flake.nix, and point esphome.<domain> back at Forge.
# After days in the cluster, copy the volume's YAMLs back first, or Forge
# loses the edits made since.

{ config, lib, mylib, pkgs, ... }:
let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };
  domain = config.networking.domain;
  serviceDomain = "esphome.${domain}";
  dataset = "tank/services/esphome";
  dataDir = "/var/lib/esphome";
  serviceEnabled = config.modules.services.esphome.enable or false;
  esphomeIds = mylib.serviceUids.esphome;
  # The dashboard's device inventory for the fleet collector: Forge's own
  # container while it runs here, otherwise the cluster's Forge-only
  # LoadBalancer (k8s-gitops docs/apps/esphome.md).
  devicesUrl =
    if serviceEnabled
    then "http://127.0.0.1:6052/devices"
    else "http://10.45.10.34:6052/devices";
  fleetMetricsFile = "/var/lib/node_exporter/textfile_collector/esphome_fleet.prom";
  fleetStatusFile = "/var/lib/node_exporter/textfile_collector/esphome_fleet_collector.prom";
  fleetMetricsPackage = pkgs.runCommand "esphome-fleet-metrics"
    {
      nativeBuildInputs = [ pkgs.python3 ];
    } ''
    mkdir -p source/esphome
    touch source/esphome/__init__.py
    cp ${./esphome/fleet_metrics.py} source/esphome/fleet_metrics.py
    cp ${./esphome/test_fleet_metrics.py} source/esphome/test_fleet_metrics.py
    cd source
    python3 -m unittest -v esphome.test_fleet_metrics
    install -Dm755 esphome/fleet_metrics.py "$out/bin/esphome-fleet-metrics"
    patchShebangs "$out/bin/esphome-fleet-metrics"
  '';

  lanCidrs = [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
  ];
in
{
  config = lib.mkMerge [
    {
      modules.services.esphome = {
        enable = false;

        # Uses default home-operations image from module
        hostNetwork = true; # needed for ICMP dashboard checks + mDNS discovery
        inherit dataDir;
        secretsFile = config.sops.secrets."esphome/secrets.yaml".path;

        reverseProxy = {
          enable = true;
          hostName = serviceDomain;
          caddySecurity = {
            enable = true;
            portal = "pocketid";
            policy = "lan-only";
            allowedNetworks = lanCidrs;
            claimRoles = [
              {
                claim = "groups";
                value = "automation";
                role = "automation";
              }
            ];
          };
          security.customHeaders = {
            "Referrer-Policy" = "strict-origin-when-cross-origin";
            "X-Frame-Options" = "SAMEORIGIN";
          };
        };

        backup = forgeDefaults.mkBackupWithTags "esphome" [ "esphome" "config" "firmware" "forge" ];

        notifications = {
          enable = true;
          channels.onFailure = [ "automation-alerts" ];
        };

        preseed = forgeDefaults.preseed;
      };
    }

    (lib.mkIf serviceEnabled {
      modules.storage.datasets.services.esphome.protection = {
        class = "standard";
        objectives = {
          onsiteRpoSeconds = 86400;
          offsiteRpoSeconds = null;
          rtoSeconds = 28800;
        };
        requiredTiers = [
          "local-snapshot"
          "replication"
          "nas-backup"
          "automated-restore"
        ];
        consistency = "crash-consistent";
        validator = "esphome-config";
        allowEmptyBootstrap = false;
      };

      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset "esphome";

      modules.alerting.rules."esphome-service-down" =
        forgeDefaults.mkServiceDownAlert "esphome" "ESPHome" "IoT firmware development";
    })

    # Monitoring stays on Forge whether the dashboard runs here or in the
    # cluster (Forge keeps the monitoring workloads).
    {
      modules.services.gatus.contributions = {
        garage-upright-freezer-esphome = {
          name = "Garage Upright Freezer ESPHome API";
          group = "Home Automation";
          url = "tcp://garage-upright-freezer.${domain}:6053";
          interval = "30s";
          conditions = [
            "[CONNECTED] == true"
            "[RESPONSE_TIME] < 1000"
          ];
          alerts = [{
            description = "The garage upright freezer ESPHome API is unreachable or taking over one second to accept connections.";
          }];
        };

        garage-chest-freezer-esphome = {
          name = "Garage Chest Freezer ESPHome API";
          group = "Home Automation";
          url = "tcp://garage-chest-freezer.${domain}:6053";
          interval = "30s";
          conditions = [
            "[CONNECTED] == true"
            "[RESPONSE_TIME] < 1000"
          ];
          alerts = [{
            description = "The garage chest freezer ESPHome API is unreachable or taking over one second to accept connections.";
          }];
        };
      };

      systemd.services.esphome-fleet-metrics = {
        description = "Export ESPHome fleet health metrics for Prometheus";
        after = [ "network-online.target" ]
          ++ lib.optional serviceEnabled "podman-esphome.service";
        wants = [ "network-online.target" ]
          ++ lib.optional serviceEnabled "podman-esphome.service";
        serviceConfig = {
          Type = "oneshot";
          User = "node-exporter";
          Group = "node-exporter";
          ExecStart = lib.concatStringsSep " " [
            "${fleetMetricsPackage}/bin/esphome-fleet-metrics"
            "--devices-url ${lib.escapeShellArg devicesUrl}"
            "--domain ${lib.escapeShellArg domain}"
            "--policy-file ${./esphome/fleet_policy.json}"
            "--metrics-file ${fleetMetricsFile}"
            "--status-file ${fleetStatusFile}"
            "--resolver-command ${pkgs.getent}/bin/getent"
            "--resolver-timeout 2"
          ];
          TimeoutStartSec = "45s";
          UMask = "0022";
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ "/var/lib/node_exporter/textfile_collector" ];
          RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
        };
      };

      systemd.timers.esphome-fleet-metrics = {
        description = "Collect ESPHome fleet health metrics every minute";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "30s";
          OnUnitActiveSec = "1m";
          AccuracySec = "5s";
          RandomizedDelaySec = "5s";
          Persistent = true;
          Unit = "esphome-fleet-metrics.service";
        };
      };

      modules.alerting.rules."esphome-fleet-collector-error" = {
        type = "promql";
        alertname = "ESPHomeFleetCollectorError";
        expr = "esphome_fleet_collector_success == 0";
        for = "2m";
        severity = "high";
        labels = { service = "esphome"; category = "monitoring"; };
        annotations = {
          summary = "ESPHome fleet collection is failing on {{ $labels.instance }}";
          description = "The collector cannot refresh ESPHome fleet health. Check: journalctl -u esphome-fleet-metrics.service";
        };
      };

      modules.alerting.rules."esphome-fleet-collector-stale" = {
        type = "promql";
        alertname = "ESPHomeFleetCollectorStale";
        expr = ''
          (time() - esphome_fleet_last_attempt_timestamp_seconds > 240)
          or absent(esphome_fleet_last_attempt_timestamp_seconds)
        '';
        for = "2m";
        severity = "high";
        labels = { service = "esphome"; category = "monitoring"; };
        annotations = {
          summary = "ESPHome fleet collector is stale on {{ $labels.instance }}";
          description = "The collector has not attempted a run for over four minutes. Check: systemctl status esphome-fleet-metrics.timer";
        };
      };
    }

    # Retention while ESPHome runs in the cluster: the same dataset,
    # sanoid/syncoid and Restic job (`service-esphome`, the name backup
    # discovery gave it) as when it ran here. The container factory created
    # the user with the pinned ids from lib/service-uids.nix; the files are
    # owned by those numbers. The build cache (/var/cache/esphome) was never
    # backed up and is not kept.
    (lib.mkIf (!serviceEnabled) {
      users.users.esphome = {
        uid = esphomeIds.uid;
        group = "esphome";
        isSystemUser = true;
        description = "ESPHome user (moved to k8s; data owner)";
      };
      users.groups.esphome.gid = esphomeIds.gid;

      modules.storage.datasets.services.esphome = {
        mountpoint = dataDir;
        recordsize = "128K";
        compression = "zstd";
        properties = { "com.sun:auto-snapshot" = "true"; };
        owner = "esphome";
        group = "esphome";
        mode = "0770";
        protection = {
          class = "standard";
          objectives = {
            onsiteRpoSeconds = 86400;
            offsiteRpoSeconds = null;
            rtoSeconds = 28800;
          };
          requiredTiers = [
            "local-snapshot"
            "replication"
            "nas-backup"
          ];
          consistency = "crash-consistent";
          validator = "esphome-config";
          allowEmptyBootstrap = false;
          notes = ''
            Moved to the k8s cluster (k8s-gitops docs/apps/esphome.md). This
            dataset is the rollback copy as of the cutover; delete it in a
            follow-up after a week.
          '';
        };
      };

      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset "esphome";

      modules.services.backup.restic.jobs.service-esphome = {
        enable = true;
        inherit (forgeDefaults.backup) repository;
        paths = [ dataDir ];
        tags = [ "esphome" "esphome" "config" "firmware" "forge" ];
        excludePatterns = config.modules.services.backup.serviceDiscovery.globalExcludes;
        frequency = "daily";
        useSnapshots = true;
        zfsDataset = dataset;
      };
    })
  ];
}

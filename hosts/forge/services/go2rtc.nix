# hosts/forge/services/go2rtc.nix
#
# go2rtc streaming relay for camera rebroadcasting.
# Converts Scrypted RTSP streams to WebRTC for Home Assistant.
#
# Architecture: Scrypted (camera source) → RTSP → go2rtc → WebRTC → Home Assistant
#
# MOVED TO THE K8S CLUSTER (carpenike/k8s-gitops docs/apps/go2rtc.md,
# ADR 0021). Merge this only at that cutover: the cluster's go2rtc running on
# VLAN 30 (10.30.0.35) and Home Assistant's WebRTC Camera entry pointed at
# it. The service, its Caddy vhost, the service-down alert and the Gatus
# check are off. The settings below stay as the record of what Forge ran.
#
# The streams below have had no source since Scrypted left Forge on
# 2026-10-31 (services/scrypted.nix): 127.0.0.1 is no longer Scrypted. A
# rollback that should show video needs them pointed at 10.30.0.31.
#
# The dataset holds nothing durable (protection class ephemeral), but it
# stays declared and snapshotted under the same name, gated on the service
# being off, so the protection manifest and the backup-guard counts do not
# move. Delete that block, and this file, after the rollback week.
#
# Rollback: scale the cluster's go2rtc to 0, set enable back to true, and
# point Home Assistant's WebRTC Camera URL back at 10.20.0.30:1984.
#
# --- What Forge ran ---------------------------------------------------------
#
# Stream configuration:
#   Streams are defined in cfg.streams as name → RTSP URL mappings.
#   Get Scrypted RTSP URLs from: Scrypted UI → Camera → Rebroadcast Plugin → RTSP URL

{ config, lib, ... }:
let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };
  inherit (config.networking) domain;
  serviceDomain = "go2rtc.${domain}";
  dataset = "tank/services/go2rtc";
  serviceEnabled = config.modules.services.go2rtc.enable or false;
in
{
  config = lib.mkMerge [
    {
      modules.services.go2rtc = {
        enable = false;
        hostname = serviceDomain;

        # Default ports (go2rtc standard)
        apiPort = 1984;
        rtspPort = 8554;
        webrtcPort = 8555;

        # Open firewall for RTSP/WebRTC streaming (Home Assistant access)
        openFirewall = true;

        # Camera streams from Scrypted Rebroadcast Plugin
        # Scrypted runs on host network, so localhost works
        streams = {
          front_door = "rtsp://127.0.0.1:39802/8aeb874bb81c6e55"; # Amcrest Doorbell
          driveway = "rtsp://127.0.0.1:39801/b66f9286d035dfa4"; # Hikvision
          patio = "rtsp://127.0.0.1:39803/64e0e7d2df00d281"; # Hikvision
        };

        # Reverse proxy with admin authentication
        reverseProxy = {
          enable = true;
          hostName = serviceDomain;
          caddySecurity = forgeDefaults.caddySecurity.admin;
        };

        # Notifications on failure
        notifications.enable = true;

        # go2rtc has minimal persistent state - backup not critical
        # but enable for config consistency
        backup = forgeDefaults.backup;
      };
    }

    # Unconditional: the same protection and snapshots whether the service
    # runs here or in the cluster (the dataset itself is declared by the
    # module when enabled, and by the block at the end when not).
    {
      modules.storage.datasets.services.go2rtc.protection = {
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
          reason = "Camera stream definitions are generated from Nix and the relay keeps no durable local state.";
        };
      };

      # ZFS replication for DR
      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset "go2rtc";
    }

    (lib.mkIf serviceEnabled {
      # Service health monitoring
      modules.alerting.rules."go2rtc-service-down" =
        forgeDefaults.mkSystemdServiceDownAlert "go2rtc" "go2rtc" "camera streaming relay";

      # Gatus endpoint for user-facing availability
      modules.services.gatus.contributions.go2rtc = {
        name = "go2rtc";
        group = "Home Automation";
        url = "http://127.0.0.1:1984/api";
        interval = "60s";
        conditions = [
          "[STATUS] == 200"
        ];
      };
    })

    # Retention while go2rtc runs in the cluster: the dataset the module
    # declared (same mountpoint and properties), and its owner, which the
    # module no longer creates. The uid comes back from /var/lib/nixos/uid-map.
    (lib.mkIf (!serviceEnabled) {
      users.users.go2rtc = {
        isSystemUser = true;
        group = "go2rtc";
        description = "go2rtc service user (moved to k8s; data owner)";
        home = "/var/lib/go2rtc";
        createHome = false;
      };
      users.groups.go2rtc = { };

      modules.storage.datasets.services.go2rtc = {
        mountpoint = "/var/lib/go2rtc";
        recordsize = "16K";
        compression = "lz4";
        properties = { "com.sun:auto-snapshot" = "true"; };
        owner = "go2rtc";
        group = "go2rtc";
        mode = "0750";
      };

      # The Restic job backup discovery gave the enabled module
      # (`backup = forgeDefaults.backup`), under the same name, so the
      # backup-guard timer count does not move during the rollback window.
      modules.services.backup.restic.jobs.service-go2rtc = {
        enable = true;
        inherit (forgeDefaults.backup) repository;
        paths = [ "/var/lib/go2rtc" ];
        tags = [ "go2rtc" ];
        excludePatterns = config.modules.services.backup.serviceDiscovery.globalExcludes;
        frequency = "daily";
      };
    })
  ];
}

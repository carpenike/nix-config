# hosts/forge/services/music-assistant.nix
#
# Music Assistant — self-hosted music library manager + multi-room media
# server on forge. Aggregates streaming/library music providers and streams to
# a wide range of players (Chromecast, Sonos, DLNA/UPnP, AirPlay, Snapcast, …).
# Upstream: https://music-assistant.io
#
# MOVED TO THE K8S CLUSTER (carpenike/k8s-gitops ADR 0019,
# docs/apps/music-assistant.md). Merge this only at that cutover: Forge's
# unit stopped and blocked, /var/lib/music-assistant copied into the cluster
# volume with matching checksums, the cluster pod running on VLAN 30 at
# 10.30.0.33, and Home Assistant's music_assistant entry pointed there.
# The service, the PO-token container, the 8095/8097 firewall openings, the
# Caddy vhost, the alerts and the Gatus check are off. The settings below
# stay as the record of what Forge ran and for rollback.
#
# The dataset is kept as the rollback copy, still snapshotted, replicated and
# backed up under the same names (the block at the end, gated on the service
# being off), as services/grocy.nix does. Only the `automated-restore` tier is
# dropped: it is the preseed unit, and there is no service for it to precede.
# Delete that block after the rollback week.
#
# Rollback: scale the cluster's music-assistant to 0 first, then set
# services.music-assistant.enable back to true, put "podman-bgutil-pot" back
# in core/systemd-restart-policy.nix and "music-assistant" back in
# failClosedUnits in flake.nix, and set Home Assistant's entry back to
# http://10.20.0.30:8095. After days in the cluster, copy the volume's /data
# back onto the dataset first, or Forge loses what changed since.
#
# --- What Forge ran ---------------------------------------------------------
#
# Why NATIVE (services.music-assistant) instead of a container:
#   Per .github/instructions/nixos-instructions.md the rule is "native when the
#   service is in nixpkgs". Music Assistant IS in nixpkgs (the upstream module
#   ships the systemd unit + provider dependency wiring), and it relies heavily
#   on host-network multicast (mDNS / UPnP-SSDP) to discover players — exactly
#   the case where a native host-networked service is simpler and more correct
#   than a bridged container (which would need host/macvlan networking anyway).
#   Forge already runs avahi + has multicast tuning (see core/system-services.nix
#   and core/networking.nix), so discovery works out of the box.
#
# Architecture:
#   browser ─► Caddy (TLS + PocketID SSO) ──► MA web UI/API (127.0.0.1:8095)
#
#   Home Assistant ─(WebSocket API)─► MA server (10.20.0.30:8095)
#                       via the core `music_assistant` integration, whose
#                       Python dep `music-assistant-client` is already wired
#                       into HA (see services/home-assistant.nix extraPackages).
#
#   players ◄─(audio stream)── MA stream server (LAN :8097)
#
#   Ports (from the upstream module / docs):
#     * 8095/tcp — web UI + WebSocket API (what humans and HA connect to).
#                  Opened only to the cluster sleds (HA); humans go via Caddy.
#                  (HA moved to the cluster on 2026-11-25.)
#     * 8097/tcp — audio stream server; players fetch the rendered stream here.
#                  Opened on the LAN manually below so players can reach it.
#                  (The pinned nixpkgs module has no `openFirewall` option, so
#                  we open the stream port ourselves; add provider-specific
#                  ports here too if you enable airplay/snapcast/squeezelite/…)
#
# Auth model:
#   Music Assistant 2.9 has built-in account/token authentication. Caddy adds a
#   second PocketID gate for the human-facing UI (caddySecurity.home requires the
#   "home" group). The HA integration and players bypass Caddy: HA connects over
#   Forge's LAN IP with its MA token, and players pull audio from the LAN stream
#   port. Port 8095 is opened only to the cluster sleds (HA moved there); human access
#   remains through the authenticated Caddy vhost.
#
# Providers:
#   Music/player providers are configured at runtime in the MA web UI and stored
#   (encrypted) in MA's own database — no Nix changes needed for most of them
#   (Chromecast, Sonos, DLNA, Spotify-via-token, etc.). The `providers` option
#   below only installs EXTRA system binaries for the providers that need them
#   (this pinned nixpkgs revision wires up: "spotify" → librespot-ma,
#   "snapcast" → snapcast, "ytmusic" → deno + ffmpeg). Start with none; add here
#   as you enable matching providers in the UI, and open any extra ports they
#   need in the firewall block below (e.g. snapcast 1780/tcp).
#
# YouTube Music PO tokens:
#   Since Google's March 2025 "Proof of Origin" (PO token) rollout, MA cannot
#   resolve YouTube Music stream URLs without a reachable PO-token server, and
#   the YT Music provider config validates this. We run the supported server
#   (brainicism/bgutil-ytdlp-pot-provider, pinned to MA's required v1.2.1) as a
#   stateless loopback container (see the `bgutil-pot` container below), and set
#   the provider's "PO Token Server URL" to http://127.0.0.1:4416.
#
# Storage (DynamicUser + ZFS):
#   The upstream module runs under systemd `DynamicUser` + `StateDirectory =
#   "music-assistant"` (→ /var/lib/music-assistant), so the runtime UID is
#   ephemeral. The backing ZFS dataset is therefore owned root:root 0700 and
#   systemd manages runtime ownership via its StateDirectory bind-mount — the
#   same proven pattern as replog / whiskey-whiskey-whiskey. `RequiresMountsFor`
#   guarantees the dataset is mounted before first write so MA's library DB
#   never lands on the rpool fallback and then gets hidden by the later mount.
#
# Pre-flight (one-time):
#   * Add household members to the PocketID "home" group (caddySecurity.home),
#     otherwise the edge denies them.
#   * After deploy: in Home Assistant add the "Music Assistant" integration and
#     point it at `http://10.20.0.30:8095` (co-located). For an existing entry,
#     update its URL without deleting the entry or replacing its MA token.

{ config
, lib
, mylib
, pkgs
, ...
}:
let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };
  storageHelpers = mylib.storageHelpers pkgs;

  serviceName = "music-assistant";
  serviceDomain = "music.${config.networking.domain}";

  listenAddr = "127.0.0.1";
  webPort = 8095; # MA web UI + WebSocket API (upstream default)
  internalBaseUrl = "http://10.20.0.30:${toString webPort}";

  # bgutil PO-token provider (required by the YouTube Music provider, see the
  # "YouTube Music PO tokens" note in the header). Stateless HTTP server, default
  # port 4416, reached by MA over loopback.
  potPort = 4416;

  # Upstream module hard-codes `StateDirectory = "music-assistant"` and the
  # `--config /var/lib/music-assistant` default → this path.
  dataDir = "/var/lib/${serviceName}";
  dataset = "tank/services/${serviceName}";
  nasRepository = config.modules.services.backup.repositories.nas-primary;
  replicationConfig = storageHelpers.mkReplicationConfig {
    inherit config;
    datasetPath = dataset;
  };

  serviceEnabled = config.services.music-assistant.enable or false;

  configureMusicAssistant = pkgs.writeShellScript "configure-music-assistant" ''
    set -euo pipefail

    settings_file="$1"
    base_url="$2"
    bind_port="$3"
    [[ -f "$settings_file" ]] || exit 0

    if ${pkgs.jq}/bin/jq -e \
      --arg base_url "$base_url" \
      --argjson bind_port "$bind_port" '
      (.core.webserver.values.base_url? == $base_url)
      and (.core.webserver.values.bind_port? == $bind_port)
      and (
        [
          (.providers // {})[]
          | select(
              .domain == "spotify"
              and .values.refresh_token? != null
              and (.values.client_id? == null or .values.client_id == "")
              and (
                .values.refresh_token_global? == null
                or .values.refresh_token_global == ""
              )
            )
        ]
        | length == 0
      )
    ' "$settings_file" >/dev/null; then
      exit 0
    fi

    tmp_file="$(mktemp "''${settings_file}.XXXXXX")"
    trap 'rm -f "$tmp_file"' EXIT

    ${pkgs.jq}/bin/jq \
      --arg base_url "$base_url" \
      --argjson bind_port "$bind_port" '
      .core.webserver.values.base_url = $base_url
      | .core.webserver.values.bind_port = $bind_port
      | .providers |= with_entries(
        if (
          .value.domain == "spotify"
          and .value.values.refresh_token? != null
          and (
            .value.values.client_id? == null
            or .value.values.client_id == ""
          )
          and (
            .value.values.refresh_token_global? == null
            or .value.values.refresh_token_global == ""
          )
        ) then
          .value.values.refresh_token_global = .value.values.refresh_token
          | del(.value.values.refresh_token)
        else
          .
        end
      )
    ' "$settings_file" > "$tmp_file"

    chmod --reference="$settings_file" "$tmp_file"
    mv "$tmp_file" "$settings_file"
    trap - EXIT

    echo "Updated Music Assistant managed configuration"
  '';
in
{
  config = lib.mkMerge [
    {
      services.music-assistant = {
        enable = false;

        # Stable nixpkgs is frozen at MA 2.6.3, whose Spotify provider crashes
        # when a valid token-refresh response omits refresh_token. Use the
        # current stable MA release from the independently updated package set.
        package = pkgs.unstable.music-assistant;

        # MA 2.9's matching module automatically includes providersBuiltins;
        # the stable 25.11 module does not, so carry that package contract here.
        # Add optional entries below as they are enabled in the MA web UI.
        #   "spotify" → pulls in librespot-ma, required by MA's Spotify music
        #   provider. Needs a Spotify Premium account, configured at runtime in
        #   the MA web UI (Settings → Music Providers → Spotify). No Nix secret
        #   and no extra firewall port: librespot connects outbound to Spotify
        #   and the rendered audio is still served via the 8097 stream port.
        #   "ytmusic" → pulls in deno + ffmpeg (deno runs yt-dlp challenge
        #   solvers with JIT, so the module also relaxes MemoryDenyWriteExecute
        #   for this unit). Needs a YouTube Music account, authenticated at
        #   runtime in the MA web UI. No Nix secret and no extra firewall port
        #   (outbound to Google; audio served via the 8097 stream port).
        #   YouTube Music ALSO requires a PO-token server (see header + the
        #   bgutil container below) — set its URL to http://127.0.0.1:4416 in
        #   the YT Music source config.
        #   "sonos" → installs the Sonos (S2) player dependency. Discovery uses
        #   the host's mDNS/UPnP multicast (avahi is already enabled on forge);
        #   players stream from the open 8097 port, so no extra firewall change.
        #   (Use "sonos_s1" instead for legacy S1 systems.)
        providers = pkgs.unstable.music-assistant.providersBuiltins ++ [
          "spotify"
          "ytmusic"
          "sonos"
        ];
      };
    }

    (lib.mkIf serviceEnabled {
      # Open the LAN-facing audio stream port so players can fetch the rendered
      # stream. The pinned nixpkgs module opens no ports itself. The web UI port
      # (8095) is opened below to the cluster sleds only; humans go through
      # Caddy. Add ports if needed
      # (e.g. snapcast 1780/tcp, slimproto 3483/9000/9090).
      networking.firewall.allowedTCPPorts = [ 8097 ];

      # Home Assistant runs in the cluster since 2026-11-25. Its integration
      # dials http://10.20.0.30:8095, and Cilium masquerades pod traffic to the
      # sled addresses 10.20.10.20-23 (10.20.10.20/30). Open 8095 to those four
      # only; everyone else still goes through Caddy.
      networking.firewall.extraCommands = ''
        iptables -w -A nixos-fw -p tcp -s 10.20.10.20/30 --dport ${toString webPort} -j nixos-fw-accept
      '';
      networking.firewall.extraStopCommands = ''
        iptables -w -D nixos-fw -p tcp -s 10.20.10.20/30 --dport ${toString webPort} -j nixos-fw-accept || true
      '';

      # Refuse to start until the ZFS dataset is mounted, otherwise systemd's
      # DynamicUser would write MA's library DB to the rpool fallback path and
      # the dataset mount would later silently hide it. (Same fix-forward as
      # replog / whiskey-whiskey-whiskey.)
      systemd.services.music-assistant.unitConfig.RequiresMountsFor = [ dataDir ];

      # The stable 25.11 module denies @resources, but MA 2.9's OpenBLAS uses
      # mbind during startup. Mirror the newer module's least-privilege filter.
      systemd.services.music-assistant.serviceConfig.SystemCallFilter = lib.mkForce [
        "@system-service"
        "~@privileged"
        "mbind"
        "@pkey"
      ];

      # Advertise the internal API URL so HA reconnects without PocketID's
      # browser login redirect. The public URL belongs only to Caddy below.
      # Preserve the unprivileged port and atomic legacy Spotify token migration;
      # subsequent starts are no-ops once the managed values are correct.
      systemd.services.music-assistant.preStart = lib.mkBefore ''
        ${configureMusicAssistant} ${dataDir}/settings.json ${internalBaseUrl} ${toString webPort}
      '';

      # Caddy edge: TLS + PocketID SSO in front of MA's authenticated web UI.
      modules.services.caddy.virtualHosts.${serviceName} = {
        enable = true;
        hostName = serviceDomain;
        backend = {
          host = listenAddr;
          port = webPort;
        };
        # Household access via the PocketID "home" group.
        caddySecurity = forgeDefaults.caddySecurity.home;
      };

      # bgutil PO-token provider for the YouTube Music source. Since Google's
      # March 2025 "Proof of Origin" rollout, Music Assistant cannot resolve
      # YouTube Music stream URLs without a PO token, and MA's YT Music provider
      # validates that a reachable PO-token server is configured. This is the
      # self-hosted equivalent of the "YT Music PO Token Generator" HA add-on.
      #
      # Stateless sidecar: no persistence, no reverse proxy. MA reaches it over
      # loopback at http://127.0.0.1:4416 (set that as the "PO Token Server URL"
      # in the YT Music source config).
      #
      # VERSION PIN: MA bundles a matching bgutil plugin and only supports a
      # specific server version — currently 1.2.1 (per the MA YouTube Music
      # docs). Do NOT let Renovate bump this independently; update it only when
      # MA's supported PO-token server version changes.
      virtualisation.oci-containers.containers.bgutil-pot = {
        image = "docker.io/brainicism/bgutil-ytdlp-pot-provider:2.0.2@sha256:d7d34108b76e52c7d3b575fe9e797e4bf41c1b2a08f80c5292eff6f851ce8472";
        autoStart = true;

        environment = {
          TZ = config.time.timeZone;
        };

        # Loopback only — consumed by Music Assistant on the same host.
        ports = [
          "127.0.0.1:${toString potPort}:4416"
        ];

        extraOptions = [
          # The server forks a headless runtime to mint tokens; --init reaps it.
          "--init"
          # Token generation (botguard/canvas) is bursty but light.
          "--memory=512m"
          "--memory-reservation=128m"
          "--cpus=1.0"
        ];
      };

      systemd.services.music-assistant = {
        requires = lib.mkAfter [ "preseed-music-assistant.service" ];
        after = lib.mkAfter [ "preseed-music-assistant.service" ];
      };

      # ZFS dataset for MA's library database + metadata cache.
      # owner=root is intentional: the upstream module uses systemd DynamicUser
      # + StateDirectory, so the runtime UID is ephemeral. systemd bind-mounts
      # the StateDirectory into place and chowns it to the DynamicUser; the ZFS
      # mountpoint only needs to be root:root 0700 for systemd to do the bind.
      modules.storage.datasets.services.${serviceName} = {
        mountpoint = dataDir;
        recordsize = "16K"; # SQLite page-aligned writes
        compression = "zstd";
        properties = {
          atime = "off";
          "com.sun:auto-snapshot" = "true";
        };
        owner = "root";
        group = "root";
        mode = "0700";
        rootOwnedReason = "Upstream module uses systemd DynamicUser; systemd manages runtime ownership via StateDirectory bind mount.";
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
            "automated-restore"
          ];
          consistency = "crash-consistent";
          validator = "music-assistant-state";
          allowEmptyBootstrap = false;
        };
      };

      # ZFS snapshots + replication to nas-1 via the standard forge template.
      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset serviceName;

      # Restic backup. The upstream module uses DynamicUser, so it doesn't plug
      # into the unified `modules.services.<name>.backup` auto-discovery — register
      # the job manually (same pattern as replog / whiskey-whiskey-whiskey).
      # `useSnapshots = true` gives a consistent snapshot of MA's SQLite library.
      modules.services.backup.restic.jobs.${serviceName} = {
        enable = true;
        repository = forgeDefaults.backup.repository;
        paths = [ dataDir ];
        tags = [
          serviceName
          "music"
          "home-automation"
          "forge"
        ];
        frequency = "daily";
        useSnapshots = true;
        zfsDataset = dataset;
      };

      # Service-down alert (native systemd unit).
      modules.alerting.rules."${serviceName}-service-down" =
        forgeDefaults.mkSystemdServiceDownAlert serviceName "Music Assistant"
          "music library & multi-room player server";

      # Service-down alert for the PO-token sidecar (YouTube Music breaks
      # silently without it).
      modules.alerting.rules."bgutil-pot-service-down" =
        forgeDefaults.mkSystemdServiceDownAlert "podman-bgutil-pot" "Music Assistant PO-Token Server"
          "YouTube Music PO-token generator";

      # Gatus blackbox check through the full Caddy + SSO path. An
      # unauthenticated probe is redirected to the PocketID portal (302),
      # which is healthy.
      modules.services.gatus.contributions.${serviceName} = {
        name = "Music Assistant";
        group = "applications";
        url = "https://${serviceDomain}";
        interval = "60s";
        conditions = [
          "[STATUS] == any(200, 302)"
          "[RESPONSE_TIME] < 5000"
        ];
        alerts = [
          {
            type = "pushover";
            sendOnResolved = true;
            failureThreshold = 3;
            successThreshold = 1;
          }
        ];
      };
    })

    (lib.mkIf serviceEnabled (
      storageHelpers.mkPreseedService {
        replicationCfg = replicationConfig;
        serviceName = serviceName;
        dataset = dataset;
        mountpoint = dataDir;
        mainServiceUnit = "music-assistant.service";
        datasetProperties = {
          recordsize = "16K";
          compression = "zstd";
          atime = "off";
          "com.sun:auto-snapshot" = "true";
        };
        resticRepoUrl = nasRepository.url;
        resticPasswordFile = nasRepository.passwordFile;
        resticPaths = [ dataDir ];
        restoreMethods = [
          "syncoid"
          "local"
        ];
        hasCentralizedNotifications = config.modules.notifications.enable or false;
        allowEmptyBootstrap = false;
        owner = "root";
        group = "root";
      }
    ))

    # Retention while Music Assistant runs in the cluster: the same dataset,
    # sanoid/syncoid and Restic job (`music-assistant`) as when it ran here,
    # so the backup-guard counts do not move. The upstream module used
    # DynamicUser, so there is no user to keep; the mountpoint stays
    # root:root 0700, as for replog in retired-to-cluster.nix.
    (lib.mkIf (!serviceEnabled) {
      modules.storage.datasets.services.${serviceName} = {
        mountpoint = dataDir;
        recordsize = "16K"; # SQLite page-aligned writes
        compression = "zstd";
        properties = {
          atime = "off";
          "com.sun:auto-snapshot" = "true";
        };
        owner = "root";
        group = "root";
        mode = "0700";
        rootOwnedReason = "Upstream module used systemd DynamicUser; the mountpoint stays root:root 0700 after the service leaves Forge.";
        protection = {
          class = "standard";
          objectives = {
            onsiteRpoSeconds = 86400;
            offsiteRpoSeconds = null;
            rtoSeconds = 28800;
          };
          # `automated-restore` dropped: it is the preseed unit, and there is
          # no service left for it to precede.
          requiredTiers = [
            "local-snapshot"
            "replication"
            "nas-backup"
          ];
          consistency = "crash-consistent";
          validator = "music-assistant-state";
          allowEmptyBootstrap = false;
          notes = ''
            Moved to the k8s cluster (k8s-gitops ADR 0019). This dataset is
            the rollback copy as of the cutover; delete it in a follow-up
            after a week.
          '';
        };
      };

      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset serviceName;

      modules.services.backup.restic.jobs.${serviceName} = {
        enable = true;
        repository = forgeDefaults.backup.repository;
        paths = [ dataDir ];
        tags = [
          serviceName
          "music"
          "home-automation"
          "forge"
        ];
        frequency = "daily";
        useSnapshots = true;
        zfsDataset = dataset;
      };
    })
  ];
}

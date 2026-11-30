# hosts/forge/services/litellm.nix
#
# MOVED TO THE K8S CLUSTER (carpenike/k8s-gitops ADR 0006,
# docs/apps/litellm.md, "Cutover"). Merge this only after that cutover:
# Forge's container stopped behind a drop-in, its `litellm` database restored
# into the cluster's postgres17, and the router's static llm.<domain> record
# deleted so the cluster publishes the name. The container, the Caddy vhost
# (and with it llm from allCaddyDnsRecords), the sops secrets, the alert, the
# Gatus check and the homepage tile go with the service. The settings below
# stay as the record of what Forge ran and for rollback.
#
# Kept for the rollback week:
#   - the `litellm` database in Forge's PostgreSQL. The provisioner never
#     drops a database or role, and pgBackRest keeps backing it up.
#   - tank/services/litellm with /var/lib/litellm/secrets/salt-key, still
#     snapshotted, replicated and backed up under the same names (the block
#     at the end, gated on the service being off), as services/grocy.nix
#     does. Only the `automated-restore` tier is dropped: it is the preseed
#     unit, which has no service left to precede.
#
# Rollback: delete the cluster's llm hostname record first (k8s-gitops
# docs/apps/litellm.md, "Rollback"), then set enable back to true and put
# Forge's llm record back on the router. Forge's database is as it was when
# its container stopped; keys made and spend recorded on the cluster since
# are not in it.
#
# Delete the retention block after the rollback week.
#
# --- What Forge ran ---------------------------------------------------------
#
# LiteLLM on forge — the one endpoint every AI client on the LAN should be
# pointed at. Reusable module: modules/nixos/services/litellm/default.nix
# (read its header first). Rebuilt 2026-09-04 onto the service factory
# alongside the new copilot-api proxy.
#
# Model routes (what clients ask for → where it goes)
# ---------------------------------------------------
#   copilot/<id>          → copilot-api via host.containers.internal:4141
#                           (Anthropic Messages path). Use for
#                           Claude models from the Copilot catalogue, e.g.
#                           copilot/claude-sonnet-4.5. `GET /v1/models` on
#                           copilot-api lists the current ids.
#   copilot-oai/<id>      → copilot-api (OpenAI chat path) for gpt-*/o*.
#   anthropic/<id>        → api.anthropic.com   (ANTHROPIC_API_KEY)
#   gemini/<id>           → Google AI Studio    (GOOGLE_API_KEY)
#   openai/<id>           → api.openai.com      (OPENAI_API_KEY)
#   claude-opus/-sonnet/-haiku
#                         → friendly aliases onto anthropic/…
#   <azure deployment>    → the ryholt-simplechat-aifoundry resource, one
#                           entry per deployment name that exists there.
#
# Provider wildcards replaced the 2025-era pinned list (claude-3, gemini-1.5
# …) so new model ids work without a deploy; the Azure entries stay explicit
# because a deployment name that is not deployed 404s.
#
# Clients
# -------
#   Claude Code:   ANTHROPIC_BASE_URL=https://llm.holthome.net
#                  ANTHROPIC_AUTH_TOKEN=<virtual key from the Admin UI>
#                  ANTHROPIC_MODEL=copilot/claude-sonnet-4.5   (or anthropic/…)
#   OpenAI SDKs:   base_url=https://llm.holthome.net/v1, api_key=<virtual key>
#
# Secrets (secrets.nix): litellm/provider-keys (env file), litellm/master_key,
# litellm/database_password, litellm/oidc-client-secret. The copilot-api
# client key is read straight from that service's generated key file.
#
# Exposure: loopback + Caddy on LAN addresses only, no caddySecurity (LiteLLM
# authenticates every API call with its own virtual keys; the Admin UI logs in
# through PocketID). Never in the Cloudflare tunnel.

{ config, lib, mylib, ... }:

let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };
  serviceName = "litellm";
  serviceEnabled = config.modules.services.${serviceName}.enable or false;
  dataDir = "/var/lib/${serviceName}";
  dataset = "tank/services/${serviceName}";
  serviceIds = mylib.serviceUids.${serviceName};
  serviceDomain = "llm.${config.networking.domain}";
  listenPort = 4100; # 4000 is TeslaMate

  copilotCfg = config.modules.services.copilot-api;
  copilotEnabled = copilotCfg.enable or false;
  copilotKeyFile =
    if copilotCfg.apiKeysFile or null != null
    then copilotCfg.apiKeysFile
    else "/var/lib/copilot-api/api-key";
  # copilot-api publishes on the default bridge's host address (see its
  # bridgePublishAddress); from a container on that network the host is
  # host.containers.internal.
  copilotBase = "http://host.containers.internal:${toString copilotCfg.port}";

  azureFoundry = "https://ryholt-simplechat-aifoundry.cognitiveservices.azure.com";
  azureDeployment = { name, apiVersion ? "2024-12-01-preview", modelInfo ? { } }: {
    inherit name modelInfo;
    model = "azure/${name}";
    apiBase = azureFoundry;
    apiKey = "AZURE_API_KEY";
    inherit apiVersion;
  };
in
{
  config = lib.mkMerge [
    {
      modules.services.litellm = {
        # Re-enabled 2026-09-04 (was off since 2026-06-01 as an unused
        # gateway) to front copilot-api for Claude Code and the household
        # agents. Off again since the k8s cutover (header).
        enable = false;

        # Source-qualified Forge pin; Renovate updates the reusable module fallback.
        # Promoted by hand (#1267).
        image = "ghcr.io/berriai/litellm:v1.100.1@sha256:a3715fa7ad8387941ab697259bd2881d68931657247a41984f90fae6d11c62bf";

        port = listenPort;

        # Deliberately NOT on forgeDefaults.podmanNetwork: PostgreSQL listens
        # on 127.0.0.1 and the default bridge (10.88.0.1) and pg_hba admits
        # only 10.88.0.0/16, so on media-services the container could not
        # reach its database (first deploy, 2026-09-04). Admitting another
        # bridge would restart PostgreSQL for every service; the default
        # network is where teslamate and mealie already reach it.

        # Provider credentials and the master key via sops (secrets.nix)
        environmentFile = config.sops.secrets."litellm/provider-keys".path;
        masterKeyFile = config.sops.secrets."litellm/master_key".path;

        # The copilot-api client key, owned by that service.
        extraCredentialFiles = lib.optionalAttrs copilotEnabled {
          COPILOT_API_KEY = copilotKeyFile;
        };

        database = {
          host = "host.containers.internal";
          port = 5432;
          name = "litellm";
          user = "litellm";
          passwordFile = config.sops.secrets."litellm/database_password".path;
          manageDatabase = true;
          localInstance = true;
        };

        # The container must reach id.holthome.net for the SSO token
        # exchange; public DNS points at Cloudflare, which hairpin NAT can't
        # reach. Caddy listens on the Podman bridge IP for exactly this.
        extraHosts = {
          "id.holthome.net" = "10.89.0.1";
        };

        # Admin UI SSO through PocketID (free tier, ≤5 users). API traffic
        # uses virtual keys; JWT API auth is enterprise-only and not used.
        sso.adminUi = {
          enable = true;
          clientId = "litellm";
          clientSecretFile = config.sops.secrets."litellm/oidc-client-secret".path;
          authorizationEndpoint = "https://id.holthome.net/authorize";
          tokenEndpoint = "https://id.holthome.net/api/oidc/token";
          userinfoEndpoint = "https://id.holthome.net/api/oidc/userinfo";
          redirectUri = "https://${serviceDomain}/sso/callback";
          scope = "openid profile email";
          # Role claim is ignored upstream (docs/workarounds.md); grant admin
          # by user id instead.
          proxyAdminId = "ryan";
        };

        # No cross-model fallbacks. With wildcard deployments for four
        # providers, a request for a model id that does not exist made the
        # router walk other providers' catalogues (gemini-exp, claude-3-haiku,
        # gpt-5-nano, ...) on 2026-09-04 — harmless only because the direct
        # keys were stale. A typo must fail, not spend on three providers.
        # Per-key: virtual keys can also carry metadata.disable_fallbacks.
        routerSettings = {
          routing_strategy = "simple-shuffle";
          num_retries = 2;
          timeout = 600;
          max_fallbacks = 0;
        };

        generalSettings = {
          # Config-defined models are mirrored into the DB so the Admin UI
          # can show and test them.
          store_model_in_db = true;
          proxy_batch_write_at = 60;
          disable_error_logs = true;
          database_connection_pool_limit = 10;
        };

        models =
          # --- GitHub Copilot via copilot-api (same Podman network) ---------
          lib.optionals copilotEnabled [
            {
              name = "copilot/*";
              model = "anthropic/*";
              apiBase = copilotBase;
              apiKey = "COPILOT_API_KEY";
            }
            {
              name = "copilot-oai/*";
              model = "openai/*";
              apiBase = "${copilotBase}/v1";
              apiKey = "COPILOT_API_KEY";
            }
          ]
          # --- Azure AI Foundry deployments --------------------------------
          ++ [
            (azureDeployment { name = "gpt-4o"; })
            (azureDeployment { name = "gpt-5"; })
            (azureDeployment { name = "gpt-5-chat"; })
            (azureDeployment { name = "gpt-5-codex"; })
            (azureDeployment { name = "gpt-5-pro"; })
            (azureDeployment { name = "gpt-5.1"; })
            (azureDeployment { name = "gpt-5.1-codex"; apiVersion = "2025-04-01-preview"; })
            (azureDeployment { name = "o3-mini"; apiVersion = "2025-01-01-preview"; })
            (azureDeployment { name = "text-embedding-3-small"; modelInfo = { mode = "embedding"; }; })

            # --- Direct providers: wildcards + aliases -----------------------
            { name = "anthropic/*"; model = "anthropic/*"; apiKey = "ANTHROPIC_API_KEY"; }
            { name = "gemini/*"; model = "gemini/*"; apiKey = "GOOGLE_API_KEY"; }
            { name = "openai/*"; model = "openai/*"; apiKey = "OPENAI_API_KEY"; }

            { name = "claude-opus"; model = "anthropic/claude-opus-5"; apiKey = "ANTHROPIC_API_KEY"; }
            { name = "claude-sonnet"; model = "anthropic/claude-sonnet-5"; apiKey = "ANTHROPIC_API_KEY"; }
            { name = "claude-haiku"; model = "anthropic/claude-haiku-4-5-20251001"; apiKey = "ANTHROPIC_API_KEY"; }
          ];

        reverseProxy = {
          enable = true;
          hostName = serviceDomain;
          # No caddySecurity: virtual keys on the API, SSO on the UI.
        };

        # 2026-09-04: the first start of v1.99 under the old 1G cap was
        # OOM-killed twice, 16s in, while Prisma ran migrations — the kernel
        # logged the litellm process at ~740MB anon RSS in a 1G cgroup, so the
        # 2025 observation (~470MB avg / 660MB peak) no longer holds for
        # startup. 2G matches the host floor for containers; steady state
        # should settle well below it.
        resources = {
          memory = "2G";
          memoryReservation = "1G";
          cpus = "1.0";
        };

        backup = forgeDefaults.mkBackupWithSnapshots serviceName;
        notifications.enable = true;
        preseed = forgeDefaults.mkPreseed [ "syncoid" "local" ];
      };
    }

    (lib.mkIf serviceEnabled {
      # The dataset only holds the generated master key (when no sops key is
      # set) and scratch; everything of value is in PostgreSQL (pgBackRest).
      modules.storage.datasets.services.${serviceName}.protection = {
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
        validator = null;
        allowEmptyBootstrap = true;
      };

      modules.backup.sanoid.datasets."tank/services/${serviceName}" =
        forgeDefaults.mkSanoidDataset serviceName;

      modules.alerting.rules."${serviceName}-service-down" =
        forgeDefaults.mkServiceDownAlert serviceName "LiteLLM" "AI gateway";

      # Make sure copilot-api's key exists before we try to load it.
      systemd.services.litellm-env = lib.mkIf copilotEnabled {
        after = [ "copilot-api-keys.service" ];
        wants = [ "copilot-api-keys.service" ];
      };

      modules.services.homepage.contributions.${serviceName} = {
        group = "Infrastructure";
        name = "LiteLLM";
        icon = "litellm";
        href = "https://${serviceDomain}/ui";
        description = "AI gateway: virtual keys, spend, model routing";
        siteMonitor = "http://localhost:${toString listenPort}/health/liveliness";
      };

      modules.services.gatus.contributions.${serviceName} = {
        name = "LiteLLM";
        group = "Infrastructure";
        url = "http://127.0.0.1:${toString listenPort}/health/liveliness";
        interval = "300s";
        conditions = [ "[STATUS] == 200" ];
      };
    })

    # Retention while LiteLLM runs in the cluster: the same dataset,
    # sanoid/syncoid and Restic job (`service-litellm`, the name backup
    # discovery gave it) as when it ran here, so the backup-guard counts do
    # not move. The factory created the user and group with the pinned ids;
    # they are declared here because the dataset is owned by them.
    (lib.mkIf (!serviceEnabled) {
      users.users.${serviceName} = {
        uid = serviceIds.uid;
        group = serviceName;
        isSystemUser = true;
        description = "LiteLLM user (moved to k8s; data owner)";
        home = "/var/empty";
      };
      users.groups.${serviceName}.gid = serviceIds.gid;

      modules.storage.datasets.services.${serviceName} = {
        mountpoint = dataDir;
        recordsize = "128K";
        compression = "zstd";
        properties = { "com.sun:auto-snapshot" = "true"; };
        owner = serviceName;
        group = serviceName;
        mode = "0750";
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
          validator = null;
          allowEmptyBootstrap = true;
          notes = ''
            Moved to the k8s cluster. This dataset holds the salt key the
            cluster's LITELLM_SALT_KEY must equal, and is the rollback copy as
            of the cutover; delete it in a follow-up after a week.
          '';
        };
      };

      modules.backup.sanoid.datasets.${dataset} =
        forgeDefaults.mkSanoidDataset serviceName;

      modules.services.backup.restic.jobs."service-${serviceName}" = {
        enable = true;
        inherit (forgeDefaults.backup) repository;
        paths = [ dataDir ];
        tags = [ serviceName ];
        excludePatterns = config.modules.services.backup.serviceDiscovery.globalExcludes;
        frequency = "daily";
        useSnapshots = true;
        zfsDataset = dataset;
      };
    })
  ];
}

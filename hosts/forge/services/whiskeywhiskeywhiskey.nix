# hosts/forge/services/whiskeywhiskeywhiskey.nix
#
# Operation W.W.W. — World War Wednesdays Command Center on forge.
# Upstream: https://github.com/carpenike/whiskey-whiskey-whiskey
#
# Architecture:
#   browser  ─┐
#             ├─► Cloudflare Tunnel (forge) ──► Caddy ──► Fastify (127.0.0.1:3417)
#   claude   ─┘                                                 │
#                                                               ▼
#                                          /var/lib/whiskey-whiskey-whiskey/db.sqlite
#
# Notes:
#   * The upstream module uses `DynamicUser` + `StateDirectory`. systemd will
#     chown the ZFS mountpoint to the ephemeral UID on every service start, so
#     the dataset is configured with `root:root 0700` and we let systemd take
#     over. No entry in `lib/service-uids.nix` is required.
#   * The app handles OIDC natively against PocketID — we deliberately skip
#     `caddySecurity` on the vhost. Caddy is a pure pass-through.
#   * Cloudflare Tunnel DNS automation uses the API-mode token registered in
#     `cloudflare-tunnel.nix`, which already has scope for whiskeywhiskeywhiskey.org.
#
# Pre-flight (one-time setup before the first apply succeeds):
#   1. In PocketID admin → OIDC Clients → Add:
#        Client ID:           whiskey-whiskey-whiskey
#        Client Secret:       <generate; copy into secrets.sops.yaml below>
#        Callback URL:        https://whiskeywhiskeywhiskey.org/api/auth/callback
#        Logout URL:          https://whiskeywhiskeywhiskey.org/
#        Groups claim:        ensure `groups` is released to this client
#        Required groups:     `www-host` (full access), `www-crew` (read-only)
#   2. Create the PocketID groups `www-host` and `www-crew` and add at least
#      one host member, then assign the client to those groups.
#   3. Encrypt the following keys via `sops hosts/forge/secrets.sops.yaml`:
#        whiskey-whiskey-whiskey:
#          anthropic_api_key:    sk-ant-...
#          api_token:            <openssl rand -hex 32>           # external bearer (MCP, curl)
#          session_secret:       <openssl rand -hex 48>           # signs the session cookie
#          oidc_client_secret:   <from PocketID admin>
#
#      Optional: if you also want to grant host access by email address
#      (independent of the `www-host` group), add a comma-separated list to
#      `settings.WWW_HOST_EMAILS` below. The PocketID group is sufficient on
#      its own — we keep this out of SOPS so it diffs cleanly.
#
# After step 3, run `task nix:apply-nixos host=forge` to bring the service up.
#
# Optional features:
#   * Partiful calendar sync — hourly poll of the host's personal Partiful
#     ICS feed to keep linked operations' date/time in sync. To enable:
#       1. Open Partiful → calendar icon below an event → iOS or Google
#          Calendar → copy the URL (it's a credential; "do not share").
#       2. `sops hosts/forge/secrets.sops.yaml` and add under
#          `whiskey-whiskey-whiskey:` the key `partiful_calendar_url: <URL>`.
#       3. Flip `whiskeyWhiskeyWhiskeyPartifulEnabled` to `true` in
#          `hosts/forge/secrets.nix`.
#       4. `task nix:apply-nixos host=forge`.
#     The bunker's timezone defaults to America/New_York (forge's TZ); set
#     `settings.PARTIFUL_TIMEZONE` if you ever need to override.
#   * Crew credentialing (upstream docs/CREW_AUTH_PLAN.md) — the host issues
#     a crew member a whiskeywhiskeywhiskey.org/join/<code> link; the invitee
#     creates their own PocketID account (scoped to the www-crew group) and
#     comes back with a bunker session bound to their roster row. To enable:
#       1. In PocketID admin → Settings → Admin → API Keys → Add API Key.
#          Name it `www-bunker`, ~1y expiry. The key is shown ONCE.
#          It CANNOT be created over the API — PocketID refuses to let one
#          API key mint another — so this step is unavoidably manual.
#          ⚠ PocketID admin keys are instance-wide and write-capable: this
#          key can touch users, groups and every OIDC client on the
#          instance. A dedicated key doesn't shrink that power, it makes
#          REVOKING the bunker's access surgical. The bunker only calls
#          GET /user-groups, POST /signup-tokens and DELETE
#          /signup-tokens/{id}, and minting is unreachable from MCP, the
#          Field Radio, and any API token by design (upstream threat model).
#       2. `sops hosts/forge/secrets.sops.yaml` and add under
#          `whiskey-whiskey-whiskey:` the key `pocketid_api_key: <key>`.
#       3. Flip `whiskeyWhiskeyWhiskeyCrewInvitesEnabled` to `true` in
#          `hosts/forge/secrets.nix`.
#       4. `task nix:apply-nixos host=forge`.
#     Phase 0 on the PocketID side (www-crew added to this client's allowed
#     groups, client logo, EMAIL_ONE_TIME_ACCESS_AS_UNAUTHENTICATED_ENABLED
#     in services/pocketid.nix) is already done — see network-config
#     docs/pocketid-site-holthome.md § "Crew-auth Phase 0".
#     Rollback: remove `www-crew` from the client's allowed groups in
#     PocketID, revoke the `www-bunker` key, flip the toggle back off.
#   * Crew invite email (upstream PR #67) — adds "ISSUE & EMAIL" beside
#     "ISSUE INVITE" on the roster panel, plus RESEND on a pending invite.
#     To enable:
#       1. Mailgun → Sending → API keys. Create a sending key scoped to
#          the whiskeywhiskeywhiskey.org domain.
#       2. `sops hosts/forge/secrets.sops.yaml` and add under
#          `whiskey-whiskey-whiskey:` the key `mailgun_api_key: <key>`.
#       3. `whiskeyWhiskeyWhiskeyInviteEmailEnabled` in secrets.nix is
#          already true — so add the key BEFORE the next deploy, or
#          activation fails at sops-install-secrets.
#       4. `task nix:apply-nixos host=forge`.
#     ⚠ The email carries a LIVE account-creating capability. Single-use,
#     7-day expiry, and a resend REVOKES the previous link. Do not reuse
#     this transport for the long-lived capability URLs (present / hub /
#     board) without a fresh decision.
#   * Pushover host-push (HOF-054) — when the daily outbox cron stages
#     auto-drafts, the bunker sends one best-effort Pushover push telling
#     the host that drafts are waiting for review (never an approval path;
#     nothing reaches guests). Whiskey uses its OWN Pushover *application
#     token* (`whiskey-whiskey-whiskey/pushover_token`) so these pushes land
#     on their own channel (distinct name/icon/sound) instead of being
#     intermixed with the shared homelab alerting application. The recipient
#     is still the shared `pushover/user-key` (same person/devices). To set
#     up: in Pushover create an Application/API Token (e.g. "W.W.W. Bunker"),
#     then `sops hosts/forge/secrets.sops.yaml` and add under
#     `whiskey-whiskey-whiskey:` the key `pushover_token: <token>`. Toggle via
#     `whiskeyWhiskeyWhiskeyPushoverEnabled` in `hosts/forge/secrets.nix`; the
#     env lines render only when alerting is enabled (which declares the
#     shared user-key).

{ config, lib, inputs, pkgs, ... }:
let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };

  serviceName = "whiskeywhiskeywhiskey";
  apexDomain = "whiskeywhiskeywhiskey.org";
  publicDomain = "warwed.com";
  wwwDomain = "www.${apexDomain}";
  cloudflareZone = apexDomain;
  pocketIdIssuer = "https://id.${config.networking.domain}";

  listenAddr = "127.0.0.1";
  listenPort = 3417; # matches the port hinted at in the upstream module example

  # Grafana Alloy's faro.receiver, defined in
  # infrastructure/observability/alloy.nix. Fronted on this vhost at /relay/*
  # so the SPA can beacon same-origin.
  faroCollectorHost = "127.0.0.1";
  faroCollectorPort = 12347;

  # systemd StateDirectory name; the upstream module hard-codes
  # `StateDirectory = "whiskey-whiskey-whiskey"`, which yields this path.
  stateDirName = "whiskey-whiskey-whiskey";
  dataDir = "/var/lib/${stateDirName}";
  # DynamicUser keeps the real StateDirectory at /var/lib/private/<name>
  # and makes /var/lib/<name> a symlink to it. The ZFS dataset has to be
  # mounted at the private path: with it mounted at the public path,
  # systemd tries to move the mountpoint into private/ on a fresh boot
  # (root is rolled back) and fails with EBUSY (status 238/STATE_DIRECTORY).
  storeDir = "/var/lib/private/${stateDirName}";
  dataset = "tank/services/${serviceName}";

  serviceEnabled = config.services.whiskey-whiskey-whiskey.enable or false;
in
{
  imports = [
    inputs.whiskey-whiskey-whiskey.nixosModules.default
  ];

  config = lib.mkMerge [
    {
      services.whiskey-whiskey-whiskey = {
        enable = true;
        package = inputs.whiskey-whiskey-whiskey.packages.${pkgs.stdenv.hostPlatform.system}.default;

        host = listenAddr;
        port = listenPort;
        dataDir = dataDir;
        logLevel = "info";

        # Non-secret OIDC + role configuration. Visible in the Nix store.
        settings = {
          WWW_OIDC_ISSUER = pocketIdIssuer;
          WWW_OIDC_CLIENT_ID = "whiskey-whiskey-whiskey";
          WWW_OIDC_REDIRECT_URI = "https://${apexDomain}/api/auth/callback";
          WWW_HOST_GROUP = "www-host";
          WWW_CREW_GROUP = "www-crew";

          # Deploy with an app input that implements the public/crew host wall.
          # Identity, MCP, and keyed links stay on the crew origin.
          PUBLIC_BASE_URL = "https://${publicDomain}";
          CREW_BASE_URL = "https://${apexDomain}";

          # Keep artifact/media directories under StateDirectory so systemd
          # sandboxing needs no extra ReadOnlyPaths overrides.
          WWW_APK_DIR = "${dataDir}/apk";
          WWW_PHOTO_DIR = "${dataDir}/op-photos";

          # OAuth RESOURCE-SERVER mode (docs/POCKETID_RESOURCE_SERVER.md).
          # With these set, the bunker stops acting as its own authorization
          # server for MCP and accepts access tokens minted by Pocket ID, so the
          # Claude MOBILE app can attach as a connector (mobile does real OAuth
          # and cannot use the mcp-remote stdio bridge). The RFC 9728 protected
          # resource metadata flips to advertise Pocket ID as the issuer.
          #
          # WWW_EXTERNAL_AS_RESOURCE is REQUIRED whenever the issuer is set —
          # the server refuses to boot with only one of them. It is the expected
          # `aud` on every incoming token and is the control that stops a token
          # Pocket ID minted for some other client being replayed here, so it
          # must match the Pocket ID API resource EXACTLY (see the API named
          # "Whiskey Whiskey Whiskey MCP"; Pocket ID strips trailing slashes and
          # so does the resource-server code).
          #
          # Deliberately NOT setting WWW_EXTERNAL_AS_REQUIRED_SCOPE: Claude picks
          # scopes from the 401's `scope` param, else the PRM's `scopes_supported`,
          # else the AS metadata. This server sends neither, so Claude will never
          # request `mcp:access` and requiring it would reject every real token.
          # The audience check is the sound control on its own.
          #
          # Rollback: drop these two lines and redeploy. The embedded
          # authorization server is still present and resumes serving.
          WWW_EXTERNAL_AS_ISSUER = pocketIdIssuer;
          WWW_EXTERNAL_AS_RESOURCE = "https://${apexDomain}/api/mcp";

          # Op cover-image generation (HOF-063). Non-secret default provider
          # selector; the matching API keys are secrets injected via the SOPS
          # env template (see hosts/forge/secrets.nix). The feature is INERT
          # until both a provider and its key are present — generate_op_cover
          # returns image-gen-provider-error otherwise. This sets the DEFAULT
          # provider (gemini, the locked HOF-063 default; every gemini cover
          # carries a SynthID provenance watermark). The generate_op_cover MCP
          # tool also accepts a per-call `provider` override, so any provider
          # whose key is enabled in secrets.nix (gemini/openai/openrouter) can
          # be used per call regardless of this default.
          IMAGE_GEN_PROVIDER = "gemini";

          # Crew credentialing (upstream docs/CREW_AUTH_PLAN.md Phase 1).
          # The PocketID instance the bunker mints crew signup tokens
          # against. Non-secret; the matching admin API key is injected
          # through the SOPS env template as WWW_POCKETID_API_KEY and is
          # gated by `whiskeyWhiskeyWhiskeyCrewInvitesEnabled` in
          # hosts/forge/secrets.nix.
          #
          # The feature is INERT until BOTH are present (and WWW_TOKEN_KEY,
          # which encrypts the stored signup token): with the key absent
          # the roster panel shows no INVITE control, /join answers 503,
          # and the mint route returns 503 with a reason. So setting the
          # URL here ahead of the key is harmless and keeps the two halves
          # in their proper repos — non-secret config in the store,
          # secret in SOPS.
          WWW_POCKETID_API_URL = pocketIdIssuer;

          # Crew invite email (upstream PR #67). Non-secret half; the
          # Mailgun API key rides the SOPS env template, gated by
          # `whiskeyWhiskeyWhiskeyInviteEmailEnabled` in secrets.nix.
          #
          # The sending domain is the apex, which is where the DKIM
          # record lives (selector `smtp`), and the From address MUST be
          # on that domain or DMARC alignment fails. Verified over DoH
          # 2026-08-29: SPF `v=spf1 include:mailgun.org ~all`, DKIM at
          # smtp._domainkey, DMARC `p=none` with Mailgun aggregate
          # reporting. (Don't verify these with `dig` from inside the
          # network — port 53 is redirected to AdGuard, which holds a
          # split-horizon rewrite for this domain and will tell you the
          # records are missing. See network-config AGENTS.md.)
          WWW_MAILGUN_DOMAIN = apexDomain;
          WWW_MAIL_FROM = "HQ COMMAND <hq@${apexDomain}>";

          # Cooklang deep-link resolver (HOF-020, upstream dbd15d8). When set,
          # recipe rows with a `cooklang_ref` gain a derived `cooklangUrl`
          # field and the Mess Hall / op-detail surfaces render a
          # "Full recipe ↗" link to the canonical .cook page. The bunker
          # fetches `<base>/api/recipes` server-side at boot + hourly, and
          # the same URL is what the client navigates to — so we point at
          # the public Caddy vhost (reachable from both forge-local and
          # household browsers). Cook is intentionally household-public
          # and unauthenticated (see services/cooklang.nix).
          COOKLANG_BASE_URL = "https://cook.holthome.net";

          # Optional: email-based host allow-list (OR'd with WWW_HOST_GROUP).
          # Uncomment if you want a fallback path that doesn't rely on PocketID
          # group membership. Comma-separated, no spaces.
          # WWW_HOST_EMAILS = "you@example.com,other@example.com";
        } // lib.optionalAttrs (config.modules.services.plex.enable or false) {
          # Optional upstream override for `capture_plex_keys` MCP lookups.
          # Upstream defaults to plex.holthome.net today; pinning here keeps
          # the deployment self-describing if upstream changes that default.
          PLEX_BASE_URL = "https://plex.${config.networking.domain}";
        };

        # Secrets are merged in via SOPS template (see hosts/forge/secrets.nix).
        # File is root-readable only; systemd reads it before dropping to the
        # DynamicUser.
        environmentFile = config.sops.templates."whiskey-whiskey-whiskey-env".path;

        # Default off — Caddy on the same host fronts the service.
        openFirewall = false;
      };

      # Refuse to start the service if the ZFS dataset isn't mounted.
      # Without this, on a fresh deploy systemd's DynamicUser will happily
      # write the SQLite DB to the rpool fallback path; the dataset gets
      # mounted on top later and silently hides the data. (We hit exactly
      # this bug on 2026-05-13 → 2026-05-14.) RequiresMountsFor pulls in
      # the matching .mount unit and waits for it before ExecStart.
      systemd.services.whiskey-whiskey-whiskey.unitConfig.RequiresMountsFor = [
        storeDir
      ];

      # Same guard for the upstream maintenance oneshot template
      # (`whiskey-www-maintenance@.service`). It shares the main service's
      # DynamicUser identity + StateDirectory and writes to the same SQLite
      # DB, so a migrate/seed run before the ZFS dataset is mounted would hit
      # the identical fallback-path data-loss bug (2026-05-13 → 2026-05-14).
      systemd.services."whiskey-www-maintenance@".unitConfig.RequiresMountsFor = [
        storeDir
      ];

      # Caddy vhost — apex, canonical hostname. Pure pass-through; the app
      # does OIDC against PocketID itself, so no caddySecurity here.
      modules.services.caddy.virtualHosts.${serviceName} = {
        enable = true;
        hostName = apexDomain;
        backend = {
          host = listenAddr;
          port = listenPort;
        };
        cloudflare = {
          enable = true;
          tunnel = "forge";
          dns.zoneName = cloudflareZone;
        };
        # Also cover Caddy-handled responses; defer to avoid duplicate upstream headers.
        security.customHeaders.">X-Robots-Tag" = "noindex, nofollow";

        # Browser telemetry (Grafana Faro RUM) beacon endpoint.
        #
        # `handle_path` strips the /relay prefix, so /relay/collect reaches
        # Alloy's faro.receiver as its native /collect route (and
        # /relay/-/ready reaches /-/ready). Despite appearing AFTER the
        # generated site-level `reverse_proxy` in the rendered Caddyfile,
        # Caddy's directive ordering runs handle_path first and it is
        # terminal for matching requests -- verified with `caddy adapt`.
        #
        # Same-origin by design: no CORS preflight, no second Cloudflare
        # hostname to provision, and an innocuous path that content blockers
        # don't recognize as an analytics endpoint. The SPA hardcodes this
        # path in src/telemetry/faro.ts -- the two must move together.
        #
        # See hosts/forge/infrastructure/observability/alloy.nix for the
        # receiver, its rate limit and payload cap.
        # The app's Prometheus endpoint is unauthenticated by design --
        # Prometheus scrapes it over loopback at 127.0.0.1:3417/metrics, which
        # keeps SOPS out of the scrape path. That is only safe because the
        # exposure is closed HERE: without this rule, /metrics would publish
        # the route table and traffic shape of the bunker to anyone who asks.
        # 404 rather than 403 so the endpoint's existence isn't confirmed.
        #
        # `handle` is terminal and Caddy orders it ahead of the generated
        # site-level reverse_proxy, the same mechanism the /relay route relies
        # on -- verified with `caddy adapt` against the rendered vhost.
        extraConfig = ''
          handle /metrics {
            respond 404
          }

          handle /relay/collect {
            request_body {
              max_size 512KB
            }
            rewrite * /collect
            reverse_proxy ${faroCollectorHost}:${toString faroCollectorPort} {
              header_up -Authorization
              header_up -Cookie
              header_up -Referer
            }
          }
        '';
      };

      # No proxy authentication on the public front door.
      # Caddy preserves Host so the app's single allowlist selects the audience.
      modules.services.caddy.virtualHosts.warwed = lib.mkIf
        (serviceEnabled && config.modules.services.caddy.enable)
        {
          enable = true;
          hostName = publicDomain;
          backend = {
            host = listenAddr;
            port = listenPort;
          };
          security.customHeaders.">X-Robots-Tag" = "noindex, nofollow";
          extraConfig = ''
            handle /metrics {
              respond 404
            }

            handle /relay/collect {
              request_body {
                max_size 512KB
              }
              rewrite * /collect
              reverse_proxy ${faroCollectorHost}:${toString faroCollectorPort} {
                header_up -Authorization
                header_up -Cookie
                header_up -Referer
              }
            }
          '';
          cloudflare = {
            enable = true;
            tunnel = "forge";
            dns.zoneName = publicDomain;
          };
        };

      # Caddy vhost — www → apex 301. handleOnly is required because we do
      # not define a `backend`; Caddy will just return the redirect.
      modules.services.caddy.virtualHosts."${serviceName}-www" = {
        enable = true;
        hostName = wwwDomain;
        handleOnly = true;
        security.customHeaders.">X-Robots-Tag" = "noindex, nofollow";
        extraConfig = ''
          redir https://${apexDomain}{uri} permanent
        '';
        cloudflare = {
          enable = true;
          tunnel = "forge";
          dns.zoneName = cloudflareZone;
        };
      };
    }

    (lib.mkIf serviceEnabled {
      # ZFS dataset for the SQLite state directory.
      # owner=root is intentional: the upstream module uses systemd
      # DynamicUser + StateDirectory, which means the runtime UID is
      # ephemeral and assigned by systemd at service start. systemd then
      # bind-mounts /var/lib/private/whiskey-whiskey-whiskey into place and
      # chowns *that* path to the DynamicUser. The actual ZFS mountpoint at
      # /var/lib/whiskey-whiskey-whiskey only needs to exist and be
      # accessible to root for systemd to do the bind. See the upstream
      # module's StateDirectoryMode = "0700" + DynamicUser = true.
      modules.storage.datasets.services.${serviceName} = {
        mountpoint = storeDir;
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
      };

      # ZFS snapshots + replication to nas-1 via the standard forge template.
      modules.backup.sanoid.datasets.${dataset} =
        forgeDefaults.mkSanoidDataset serviceName;

      # Restic backup. The upstream service uses DynamicUser so it doesn't
      # plug into the unified `modules.services.<name>.backup` auto-discovery
      # path — we register the job manually. `useSnapshots = true` gives us a
      # consistent SQLite snapshot at backup time.
      modules.services.backup.restic.jobs.${serviceName} = {
        enable = true;
        repository = forgeDefaults.backup.repository;
        paths = [ storeDir ];
        tags = [ serviceName "sqlite" "forge" ];
        frequency = "daily";
        useSnapshots = true;
        zfsDataset = dataset;
      };

      # Service-down alert (native systemd unit).
      modules.alerting.rules."${serviceName}-service-down" =
        forgeDefaults.mkSystemdServiceDownAlert
          "whiskey-whiskey-whiskey"
          "WhiskeyWhiskeyWhiskey"
          "Operation W.W.W. command center";

      # Browser-side error alert.
      #
      # Gatus and the systemd alert above both answer "is the server up".
      # Neither notices the failure mode that actually reaches guests: the
      # server is healthy, returns 200, and the SPA throws in their browser
      # -- a bad deploy, a null field the UI didn't guard, a broken share
      # page on op night. Before this rule the telemetry recorded those
      # silently and someone had to think to go look at the dashboard.
      #
      # Counter comes from Alloy's faro.receiver (see
      # infrastructure/observability/alloy.nix); `increase` handles the reset
      # when Alloy restarts.
      #
      # Threshold reasoning: real traffic here is a handful of sessions a
      # week, so a sustained handful of exceptions is not noise -- it is the
      # app broken for whoever is using it. One transient error should not
      # page anybody, hence >3 rather than >0, and `for` guards against a
      # single scrape blip. This is deliberately NOT a rate: at this traffic
      # volume a per-second rate is always ~0 and would never fire.
      modules.alerting.rules."${serviceName}-browser-exceptions" = {
        type = "promql";
        alertname = "WhiskeyBrowserExceptions";
        expr = "increase(faro_receiver_exceptions_total[15m]) > 3";
        for = "5m";
        severity = "medium";
        labels = {
          service = serviceName;
          category = "application";
        };
        annotations = {
          summary = "Operation W.W.W. is throwing JavaScript errors at users";
          description =
            "More than 3 browser exceptions in 15 minutes from W.W.W. public, crew, or kiosk pages. "
            + "The server may be perfectly healthy -- this is the client failing. "
            + "Check the Applications / W.W.W. Browser Telemetry dashboard, or "
            + "query Loki directly. Stack traces are minified; app_version on each "
            + "entry is the full git SHA, so compare against the deployed commit.";
          command = ''logcli query '{job="faro", kind="exception"}' --since=30m'';
        };
      };

      # Gatus blackbox check from the public side. Lets us know if the full
      # Cloudflare → tunnel → Caddy → app path is healthy.
      modules.services.gatus.contributions.${serviceName} = {
        name = "Whiskey Whiskey Whiskey";
        group = "applications";
        url = "https://${apexDomain}";
        interval = "60s";
        conditions = [
          # The SPA root is behind OIDC, so 200 or 302 are both healthy.
          "[STATUS] == any(200, 302)"
          "[RESPONSE_TIME] < 5000"
        ];
        alerts = [{
          type = "pushover";
          sendOnResolved = true;
          failureThreshold = 3;
          successThreshold = 1;
        }];
      };
    })
  ];
}

{ config, lib, pkgs, ... }:
let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };
  inherit (lib) mkMerge mkDefault;
  inherit (config.networking) domain;

  # Use a distinct hostname while Authelia still occupies auth.<domain>
  serviceDomain = "id.${domain}";
  dataset = "tank/services/pocketid";
  dataDir = "/var/lib/pocket-id";
  pocketIdPort = 1411;
  metricsPort = 9464;

  caddyClientSecretEnvVar = "CADDY_SECURITY_POCKETID_CLIENT_SECRET";
  metadataUrl = "https://${serviceDomain}/.well-known/openid-configuration";
  internalAppUrl = "https://${serviceDomain}";

  # Transform rules for caddy-security portal
  # - 'authenticated' role for general access control
  # - 'authp/user' role for API features
  # NOTE: The settings/profile page requires deploying the separate Profile UI app
  # For now, API key auth uses the local identity store configured above
  portalTransforms = ''
    transform user {
      match realm forge-pocketid
      action add role authenticated
    }

    transform user {
      match realm forge-pocketid
      action add role authp/user
    }
  '';

  # Caddy Security tokens are issued by the hostname that handles the callback.
  # Keep them host-only so one app cannot reuse another app's issuer-bound token.
  # Rotated names make browsers ignore legacy .holthome.net AUTHP_* cookies.
  sessionIdCookieName = "AUTHP_HOST_SESSION_ID";
  accessTokenCookieName = "AUTHP_HOST_ACCESS_TOKEN";
  portalExtraConfig = ''
    set session_id cookie name ${sessionIdCookieName}
    set redirect_url cookie name AUTHP_HOST_REDIRECT_URL
    set sandbox_id cookie name AUTHP_HOST_SANDBOX_ID
    set id_token cookie name AUTHP_HOST_ID_TOKEN
    set access_token cookie name ${accessTokenCookieName}
    set refresh_token cookie name AUTHP_HOST_REFRESH_TOKEN

    ${portalTransforms}
  '';
  serviceEnabled = config.modules.services.pocketid.enable or false;

  # Since caddy-security v1.4.x, authorization policies no longer inherit a
  # portal's custom cookie names: each policy is pinned to the defaults
  # (AUTHP_ACCESS_TOKEN / AUTHP_SESSION_ID) unless it names its own
  # (caddy-security caddyfile_resolve.go, "Custom names require an explicit
  # policy list"). Without these lines every policy ignores the
  # AUTHP_HOST_ACCESS_TOKEN cookie the portal just issued, reports "no token
  # found", expires the cookie and redirects back to the IdP: an endless
  # login loop on every caddy-security-protected host.
  policyExtraConfig = ''
    set session_id cookie name ${sessionIdCookieName}
    set access_token cookie name ${accessTokenCookieName}
  '';

  # The login page's backdrop, RENDERED AT BUILD TIME from a checked-in
  # script rather than committed as an opaque blob.
  #
  # Pocket ID keeps its branding images as plain files under
  # <dataDir>/uploads/application-images/, which is service state, not Nix.
  # They survive the nightly rebuild but are invisible to git and would be
  # lost silently on a bare-metal restore, with no record of what they were
  # or where they came from. Generating from a seeded stdlib script makes
  # the asset reproducible from text: same input, same bytes, forever, and
  # a reviewable diff when it changes.
  #
  # Wrapped in a derivation deliberately. A bare `./pocketid-assets/...`
  # path used at RUNTIME evaluates fine and then 404s on the host, because
  # flake source paths are not part of the system closure — only what a
  # derivation pulls in is copied to the store.
  pocketIdBranding = pkgs.runCommand "central-records-branding"
    {
      nativeBuildInputs = [ pkgs.python3 pkgs.libwebp ];
    } ''
    mkdir -p "$out"
    python3 ${./pocketid-assets/backdrop.py} backdrop.png
    cwebp -quiet -q 88 backdrop.png -o "$out/background.webp"
    python3 ${./pocketid-assets/mark.py} "$out"
  '';

in
{
  config = mkMerge [
    {
      modules.services.pocketid = {
        enable = true;
        package = pkgs.unstable.pocket-id;
        dataDir = dataDir;
        publicUrl = "https://${serviceDomain}";
        environmentFile = config.sops.secrets."pocketid/environment".path;
        listen = {
          address = "127.0.0.1";
          port = pocketIdPort;
        };
        database.backend = "sqlite";
        extraSettings = {
          INTERNAL_APP_URL = internalAppUrl;
          LOG_LEVEL = "info";
          LOG_JSON = true;
          METRICS_ENABLED = true;
          UI_CONFIG_DISABLED = true;

          # ── Branding ─────────────────────────────────────────────────
          # Both of these only take effect BECAUSE UI_CONFIG_DISABLED is
          # true above: under the declarative posture Pocket ID reads UI
          # config from the environment and falls back to its own
          # defaults for anything unset, while the admin UI and the API
          # both refuse config writes. There is no other way to set them.
          #
          # INSTANCE-WIDE — this is the front door for all 22 OIDC
          # clients (Grafana, Paperless, Actual Budget, Mealie, ...), so
          # the name is deliberately institutional rather than themed. It
          # has to describe an identity provider without reading as a
          # costume in front of a budgeting app.
          #
          # "Central Records" also closes a real defect rather than just
          # decorating. The bunker's crew-auth copy already calls this
          # instance Central Records in nine places (whiskey-whiskey-
          # whiskey: server/routes/join.ts, server/lib/invite-email.ts,
          # server/routes/roster-invite.ts) — but the page an invitee
          # actually landed on said "Pocket ID". A stranger's product
          # name, at the exact moment someone is deciding whether a link
          # that arrived by email is legitimate. The screen now matches
          # the orders that sent them there.
          APP_NAME = "Central Records";

          # Olive drab, lifted verbatim from the bunker's own palette
          # (--olive, whiskey-whiskey-whiskey src/styles/global.css).
          # Muted enough to read as a serious institutional green in
          # front of the household's other services rather than as a WWII
          # skin. Per-client logos already carry whatever brand each app
          # needs — Whiskey is the only client that sets one today.
          #
          # Pocket ID 3.x replaced ACCENT_COLOR with the APPEARANCE JSON
          # object; its `primary` field is the accent colour (frontend
          # appearance.svelte.ts). Unset fields keep Pocket ID's defaults.
          APPEARANCE = builtins.toJSON { primary = "#4a4d2a"; };

          # Branding images, served straight from the store. Pocket ID 3.1+
          # reads these paths on start and locks the images in the admin UI,
          # so the store copy always wins and nothing lives in service state.
          LOGO_LIGHT_PATH = "${pocketIdBranding}/logo.svg";
          LOGO_DARK_PATH = "${pocketIdBranding}/logo.svg";
          FAVICON_PATH = "${pocketIdBranding}/favicon.ico";
          BACKGROUND_IMAGE_PATH = "${pocketIdBranding}/background.webp";
          # Client ID Metadata Documents (CIMD), required for the Claude mobile
          # connector to reach whiskeywhiskeywhiskey.org/api/mcp. An EMPTY
          # allowlist (the default) disables metadata-document clients and makes
          # discovery advertise `client_id_metadata_document_supported: false`,
          # which sends Claude down the Dynamic Client Registration path that
          # Pocket ID does not implement.
          #
          # Scoped to the /oauth/ subtree deliberately, NOT `https://claude.ai/**`:
          # published Claude artifacts are served under claude.ai/code/artifact/...,
          # so a whole-origin wildcard would let a crafted artifact register itself
          # as an OAuth client. `**` is a globstar and crosses path segments; a
          # single `*` would not.
          #
          # Grok's MCP connector authenticates as Cursor's public CIMD client
          # (its document lists grok.com's callback). Exact URL, not a glob:
          # cursor.com serves other content that must not register as a client.
          CIMD_URL_ALLOWLIST = ''["https://claude.ai/oauth/**","https://vscode.dev/oauth/client-metadata.json","https://cursor.com/oauth/mcp-client.json"]'';
          # Signup posture: token-only. SECURITY-IDENTICAL to the previous
          # implicit default of "disabled" — the backend gate is a single
          # line (backend/internal/usersignup/service.go):
          #
          #   if config.AllowUserSignups.String() != "open" && !tokenProvided {
          #       return ..., apperror.OpenSignupDisabled()
          #   }
          #
          # i.e. signup is permitted whenever a valid signup token is
          # presented, and ONLY "open" allows signup with no token at all.
          # So "disabled" and "withToken" behave identically on the wire;
          # neither permits open registration.
          #
          # The difference is the UI, and it matters. Under "disabled" the
          # signup page's onMount sets the error unconditionally:
          #
          #   if (!allowUserSignups || allowUserSignups === 'disabled') {
          #       error = m.user_signups_are_disabled(); return;
          #   }
          #
          # ...without checking for the token, while the form itself renders
          # on `allowUserSignups === 'open' || data.token`. A crew member
          # redeeming a perfectly valid invite therefore lands on a red X
          # reading "User signups are currently disabled" ABOVE a working
          # form. It succeeds if they push through, but it reads as broken —
          # which is the exact "this looks broken, I'll text the host"
          # failure the whole crew-auth flow exists to eliminate.
          # "withToken" silences the false alarm and still errors correctly
          # when a token really is missing.
          ALLOW_USER_SIGNUPS = "withToken";

          # Self-service email one-time access: the login page offers
          # "email me a login link", which lands the user on /lc/<token>.
          # Upstream-rate-limited (3 requests per 10 min) and it delivers
          # through the SMTP config already set here.
          #
          # Required by the Whiskey crew-auth flow (whiskey-whiskey-whiskey
          # docs/CREW_AUTH_PLAN.md § Recovery): SESSION_DURATION is 60
          # minutes, so a crew member who SKIPS passkey registration during
          # signup needs an emailed link at nearly every future login, not
          # just after losing a device. Without this they are locked out
          # and the host is the help desk.
          #
          # INSTANCE-WIDE: this affects every user of all ~30 clients here,
          # not just the bunker's. Assessed and accepted — accounts still
          # only reach clients their groups allow, the endpoint is rate
          # limited, and the admin-issued variant
          # (EMAIL_ONE_TIME_ACCESS_AS_ADMIN_ENABLED) was already on.
          #
          # Note the app config on this instance is DECLARATIVE
          # (UI_CONFIG_DISABLED above): the API and the admin UI both
          # refuse config writes, so this env var is the only way to set
          # it. See network-config docs/pocketid-site-holthome.md.
          #
          # Pocket ID 3.x setting (replaces 2.x's
          # EMAIL_ONE_TIME_ACCESS_AS_UNAUTHENTICATED_ENABLED). "enabled"
          # rather than "optIn": crew members must not have to find a
          # preference before their first emailed link works. 3.4 sends a
          # confirmation mail instead of a code to an unconfirmed address.
          # Admins stay excluded (EMAIL_LOGIN_CODES_FOR_ADMINS defaults to
          # false), so an inbox alone can't sign in as an admin.
          EMAIL_LOGIN_CODES = "enabled";

          FILE_BACKEND = "filesystem"; # Required to be "filesystem", "database", or "s3" in v1.16.0+
          UPLOAD_PATH = "${dataDir}/uploads";
          KEYS_STORAGE = "database";
          KEYS_PATH = "${dataDir}/keys";
          ENCRYPTION_KEY_FILE = toString config.sops.secrets."pocketid/encryption_key".path;
        };

        reverseProxy = {
          enable = true;
          hostName = serviceDomain;
          backend = {
            host = "127.0.0.1";
            port = pocketIdPort;
          };
          security = {
            hsts = {
              enable = true;
              maxAge = 15552000;
              includeSubDomains = true;
              preload = false;
            };
            customHeaders = {
              "X-Frame-Options" = "DENY";
              "X-Content-Type-Options" = "nosniff";
            };
          };
        };

        metrics = {
          enable = true;
          port = metricsPort;
          interface = "127.0.0.1";
          labels = {
            service = "pocket-id";
            service_type = "identity";
            exporter = "otel";
          };
        };

        backup = forgeDefaults.mkBackupWithTags "pocketid" [ "identity" "pocketid" "sqlite" ];

        preseed = forgeDefaults.mkPreseed [ "syncoid" "local" ];

        # Sent through the cluster's Stalwart (k8s-gitops docs/apps/mail.md),
        # which signs the mail and relays it out through SMTP2GO. The login is
        # an app password on the Stalwart account auth@holthome.net, so it is
        # checked without Pocket ID and the two do not need each other to
        # start. With the cluster down, only email stops; passkeys still work.
        # Stalwart refuses a fromAddress that is not the account's own, and
        # the certificate covers mx.holthome.net only.
        smtp = {
          enable = true;
          host = "mx.holthome.net";
          port = 465;
          fromAddress = "auth@holthome.net";
          username = "auth@holthome.net";
          passwordFile = config.sops.secrets."pocketid/smtp_password".path;
          tlsMode = "tls";
          skipCertVerify = false;
          sendLoginNotifications = true;
          sendAdminOneTimeCodes = true;
          sendApiKeyExpiry = true;
          allowUnauthenticatedOneTimeCodes = false;
        };
      };

    }

    (lib.mkIf serviceEnabled {
      modules.storage.datasets.services.pocketid.protection = {
        class = "critical";
        objectives = {
          onsiteRpoSeconds = 900;
          offsiteRpoSeconds = 86400;
          rtoSeconds = 7200;
        };
        requiredTiers = [
          "local-snapshot"
          "replication"
          "nas-backup"
          "offsite-backup"
          "automated-restore"
        ];
        consistency = "crash-consistent";
        validator = "pocketid-sqlite";
        allowEmptyBootstrap = false;
      };

      # Service availability alert
      modules.alerting.rules."pocketid-service-down" =
        forgeDefaults.mkSystemdServiceDownAlert "pocket-id" "PocketID" "identity provider";

      modules.services.caddy.virtualHosts.pocketid.cloudflare = {
        enable = true;
        tunnel = "forge";
      };

      modules.services.caddy.security = {
        enable = mkDefault true;

        identityProviders.pocketid = {
          driver = "generic";
          realm = "forge-pocketid";
          clientId = "caddy-security";
          clientSecretEnvVar = caddyClientSecretEnvVar;
          scopes = [ "openid" "profile" "email" "groups" ];
          baseAuthUrl = "https://${serviceDomain}";
          metadataUrl = metadataUrl;
        };

        # Local identity store for user-generated API keys
        # Users can generate personal API keys via the portal UI at /settings
        # These keys are stored in a local JSON file and validated via caddy-security
        localIdentityStores.localdb = {
          realm = "local";
          path = "/var/lib/caddy/auth/users.json";
        };

        authenticationPortals.pocketid = {
          identityProviders = [ "pocketid" ];
          # Enable local identity store for user-generated API keys
          identityStores = [ "localdb" ];
          cookie = {
            insecure = false;
          };
          extraConfig = portalExtraConfig;
        };

        authorizationPolicies = {
          default = {
            authUrl = "/caddy-security/oauth2/forge-pocketid";
            extraConfig = policyExtraConfig;
            allowRoles = [ "authenticated" ];
            # Enable API key authentication via local identity store
            apiKeyAuth = {
              enable = true;
              portal = "pocketid";
              realm = "local";
            };
          };

          admins = {
            authUrl = "/caddy-security/oauth2/forge-pocketid";
            extraConfig = policyExtraConfig;
            allowRoles = [ "admins" ];
            apiKeyAuth = {
              enable = true;
              portal = "pocketid";
              realm = "local";
            };
          };

          media = {
            authUrl = "/caddy-security/oauth2/forge-pocketid";
            extraConfig = policyExtraConfig;
            allowRoles = [ "media" ];
            apiKeyAuth = {
              enable = true;
              portal = "pocketid";
              realm = "local";
            };
          };

          home = {
            authUrl = "/caddy-security/oauth2/forge-pocketid";
            extraConfig = policyExtraConfig;
            allowRoles = [ "home" ];
            apiKeyAuth = {
              enable = true;
              portal = "pocketid";
              realm = "local";
            };
          };

          lan-only = {
            authUrl = "/caddy-security/oauth2/forge-pocketid";
            extraConfig = policyExtraConfig;
            allowRoles = [ "automation" ];
          };
        };
      };

      # Dataset replication
      modules.backup.sanoid.datasets.${dataset} = forgeDefaults.mkSanoidDataset "pocketid";
    })
  ];
}

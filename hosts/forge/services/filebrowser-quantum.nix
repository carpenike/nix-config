# FileBrowser Quantum authenticated media browser.
{ config, lib, ... }:

let
  forgeDefaults = import ../lib/defaults.nix { inherit config lib; };
  serviceEnabled = config.modules.services.filebrowserQuantum.enable or false;
  serviceDomain = "files.${config.networking.domain}";
  mediaPath = "${config.modules.storage.nfsMounts.media.localPath}/media";
in
{
  config = lib.mkMerge [
    {
      modules.services.filebrowserQuantum = {
        enable = true;
        sourcePath = mediaPath;
        sourceName = "Media";
        nfsMountDependency = "media";

        oidc = {
          enable = true;
          adminGroup = "quantum-admins";
          clientId = "quantum";
          clientSecretFile = config.sops.secrets."filebrowser-quantum/oidc-client-secret".path;
          issuerUrl = "https://id.${config.networking.domain}";
          userGroups = [ "media" ];
        };

        reverseProxy = {
          enable = true;
          hostName = serviceDomain;
        };
      };

      modules.services.caddy.virtualHosts.${serviceDomain}.cloudflare = {
        enable = true;
        tunnel = "forge";
        dns = {
          recordType = "CNAME";
          target = "forge.${config.networking.domain}";
          proxied = false;
          ttl = 3600;
          comment = "FileBrowser Quantum media browser";
        };
      };
    }

    (lib.mkIf serviceEnabled {
      # OIDC discovery goes to id.<domain> through Caddy at startup, and the
      # service exits if that fails. On a cold boot it raced Caddy/Pocket ID
      # (TLS "internal error") and hit its start limit, so start after them
      # and keep retrying instead of giving up.
      systemd.services.filebrowser-quantum = {
        wants = [ "caddy.service" "pocket-id.service" ];
        after = [ "caddy.service" "pocket-id.service" ];
        unitConfig.StartLimitIntervalSec = lib.mkForce 0;
        serviceConfig.RestartSec = lib.mkForce "15s";
      };

      modules.services.gatus.contributions.filebrowser-quantum = {
        name = "Files";
        group = "Media";
        url = "http://127.0.0.1:3924/health";
        interval = "60s";
        conditions = [
          "[STATUS] == 200"
          "[RESPONSE_TIME] < 2000"
        ];
      };

      modules.alerting.rules."filebrowser-quantum-service-down" =
        forgeDefaults.mkSystemdServiceDownAlert
          "filebrowser-quantum"
          "FileBrowser Quantum"
          "modern authenticated media file browser";

      modules.services.homepage.contributions.filebrowser-quantum = {
        group = "Media";
        name = "Files";
        icon = "mdi-folder-multiple-image";
        href = "https://${serviceDomain}";
        description = "Browse shared media files";
        siteMonitor = "http://127.0.0.1:3924/health";
      };
    })
  ];
}

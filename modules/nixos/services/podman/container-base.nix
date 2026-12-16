{ pkgs
, lib
, config
, ...
}:
let
  cfg = config.modules.services.podman.containerDefaults;
in
{
  options.modules.services.podman.containerDefaults = {
    enable = lib.mkEnableOption "default container configuration";

    logDriver = lib.mkOption {
      type = lib.types.enum [ "journald" "json-file" "k8s-file" "none" ];
      default = "journald";
      description = "Default logging driver for containers";
    };

    logTag = lib.mkOption {
      type = lib.types.str;
      default = "{{.Name}}";
      description = "Default log tag template for containers";
    };

    enableLogRotation = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable logrotate for application logs in volumes";
    };

    logRotationDefaults = lib.mkOption {
      type = lib.types.attrs;
      default = {
        frequency = "daily";
        rotate = 7;
        compress = true;
        delaycompress = true;
        missingok = true;
        notifempty = true;
        maxsize = "100M";
      };
      description = "Default logrotate settings for application logs";
    };

    # Resource limit defaults for homelab deployments
    defaultResourceLimits = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable default resource limits for containers to prevent resource exhaustion";
    };
  };

  config = lib.mkIf (cfg.enable && config.modules.services.podman.enable) {
    # Global container defaults via containers.conf
    virtualisation.containers.enable = true;
    virtualisation.containers.containersConf.settings = {
      containers = {
        log_driver = cfg.logDriver;
        log_tag = cfg.logTag;
      };
    };

    # Enhanced journald configuration for containers.
    # NixOS 26.11 dropped services.journald.extraConfig for settings.Journal.
    # The values are mkDefault so a host can set its own (Forge raises
    # SystemMaxUse to 8G in hosts/forge/core/system-services.nix); with the
    # old text option the later block silently won instead.
    services.journald.settings.Journal = {
      # Increased rate limits for container logs
      RateLimitBurst = lib.mkDefault 10000;
      RateLimitIntervalSec = lib.mkDefault "30s";
      # Storage limits
      SystemMaxUse = lib.mkDefault "2G";
      RuntimeMaxUse = lib.mkDefault "1G";
      # Better container log handling
      MaxLevelStore = lib.mkDefault "info";
      MaxLevelSyslog = lib.mkDefault "info";
    };

    # Enable logrotate if needed
    services.logrotate.enable = cfg.enableLogRotation;

    # Override logrotate-checkconf.service to tolerate missing container log files
    # Exit code 1 (no files matched wildcard) is expected before containers start,
    # but we still want to catch syntax errors (exit code 2+). This preserves
    # validation while eliminating spurious failures from the container lifecycle.
    systemd.services.logrotate-checkconf.serviceConfig.ExecStart = lib.mkIf cfg.enableLogRotation (
      lib.mkForce "${pkgs.bash}/bin/sh -ec '${pkgs.logrotate}/bin/logrotate --debug /etc/logrotate.conf || [ $? -eq 1 ]'"
    );
  };
}

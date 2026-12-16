{
  # Core system-level service configurations for forge
  # This file contains OS-level service configurations:
  # - rsyslogd: Omada device log relay to Loki
  # - journald: Persistent logging configuration
  # - avahi: mDNS/DNS-SD for HomeKit and local service discovery

  # Avahi mDNS daemon for HomeKit integration (Scrypted, ESPHome, etc.)
  # Required for services that need to advertise via Bonjour/mDNS
  services.avahi = {
    enable = true;
    nssmdns4 = true; # Enable mDNS resolution in NSS for .local domains
    # NixOS 26.11 moved the publish.* options to settings.publish.
    settings.publish = {
      disable-publishing = false;
      publish-addresses = true; # Publish host addresses
      publish-workstation = false; # Don't publish workstation service
    };
    # Allow containers to use host Avahi via socket
    # The socket is at /var/run/avahi-daemon/socket
  };

  # DBus is required for Avahi (usually enabled by default, but ensure it's explicit)
  services.dbus.enable = true;

  # Add software thermal management on top of the CPU's hardware protection.
  # This provides earlier throttling if the liquid-cooling loop degrades again.
  services.thermald.enable = true;

  # Rsyslog configuration for Omada device log relay
  # Receives syslog from Omada network devices and forwards to Loki
  services.rsyslogd = {
    enable = true;
    extraConfig = ''
      global(workDirectory="/var/spool/rsyslog")
      global(maxMessageSize="64k")

      # Load message modification module
      module(load="mmjsonparse")

      template(name="OmadaToRFC5424" type="string"
        string="<134>1 %timegenerated:::date-rfc3339% %fromhost% omada - - [omada@47450 src_ip=\"%fromhost-ip%\"] %$.cleanmsg%\n")

      # Unescaped message template for file sink (preserve embedded newlines)
      template(name="OmadaRawUnescaped" type="string"
        string="%timegenerated:::date-rfc3339% src_ip=%fromhost-ip% %$.cleanmsg%\n")

      ruleset(name="omada_devices") {
        # Convert Omada's literal CR/LF markers into real newlines and strip residuals
        set $.cleanmsg = replace($msg, "#015#012", "\n");
        set $.cleanmsg = replace($.cleanmsg, "#012", "\n");
        set $.cleanmsg = replace($.cleanmsg, "#015", "");
        # Split on newlines - rsyslog will process each line separately
        # The key is to configure the input to parse multi-line packets
        action(type="omfile" file="/var/log/omada-relay.log" template="OmadaToRFC5424")

        # Raw sink with unescaped newlines for Promtail file tailing
        action(type="omfile" file="/var/log/omada-raw.log" template="OmadaRawUnescaped")

        action(
          type="omfwd" Target="127.0.0.1" Port="1516" Protocol="udp" template="OmadaToRFC5424"
          queue.type="LinkedList" queue.size="10000" queue.dequeueBatchSize="200"
          action.resumeRetryCount="-1" action.resumeInterval="5"
        )
        stop
      }

      # UDP input for Omada syslog (rate limiting configured on input)
      module(load="imudp")
      input(
        type="imudp"
        port="1514"
        ruleset="omada_devices"
        # Rate limit to protect against bursts (set on input; not supported on module load)
        rateLimit.Interval="5"
        rateLimit.Burst="10000"
      )

      module(load="impstats" interval="60" severity="7" log.file="/var/log/rsyslog-stats.log")
    '';
  };

  # Enable persistent journald storage for log retention across reboots
  # Critical for disaster recovery operation visibility and debugging
  #
  # History: under the old `services.journald.extraConfig` text option, this
  # block and podman's container-base both wrote SystemMaxUse, and whichever
  # landed last silently won (once capping forge at 500M). Since NixOS 26.11
  # both use settings.Journal; container-base sets mkDefault values, so the
  # values here win explicitly.
  #
  # At ~147k lines/day (roughly 500M) that cap held about ONE DAY of history on
  # a host with 335G free, which is how the 2026-08-12 Hermes MCP outage became
  # undiagnosable from the journal three days later: 2 surviving lines for
  # 08-13, 13 for 08-14. 8G buys ~2 weeks, which is the window an incident is
  # actually investigated in. Raise it if that still proves too short; there is
  # ample room.
  services.journald = {
    settings.Journal = {
      Storage = "persistent";
      SystemMaxUse = "8G";
      RuntimeMaxUse = "1G";
      MaxFileSec = "1month";
    };
  };

  # Logrotate for rsyslog-managed files (not handled by journald)
  # Without this, /var/log/messages grows unbounded (reached 205GB)
  services.logrotate.settings = {
    rsyslog-messages = {
      files = [ "/var/log/messages" "/var/log/warn" ];
      rotate = 4;
      frequency = "weekly";
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      postrotate = "systemctl kill -s HUP syslog.service || true";
      su = "root root";
    };
    rsyslog-stats = {
      files = [ "/var/log/rsyslog-stats.log" ];
      rotate = 2;
      frequency = "weekly";
      compress = true;
      missingok = true;
      notifempty = true;
      su = "root root";
    };
    omada-logs = {
      files = [ "/var/log/omada-relay.log" "/var/log/omada-raw.log" ];
      rotate = 4;
      frequency = "weekly";
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      postrotate = "systemctl kill -s HUP syslog.service || true";
      su = "root root";
    };
  };

  # Fix journald startup race condition with impermanence bind mounts
  # Ensure journald waits for /var/log to be properly mounted before starting
  systemd.services.systemd-journald.unitConfig.RequiresMountsFor = [ "/var/log/journal" ];
}

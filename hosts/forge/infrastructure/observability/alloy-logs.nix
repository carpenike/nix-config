# Grafana Alloy — journal and Omada log shipping to Loki.
#
# Replaces Promtail, which NixOS 26.11 removed (package and module) after it
# reached end of life. This is a one-to-one port of the three scrape jobs
# Promtail ran on Forge, and it keeps the same stream labels so existing Loki
# queries, dashboards and alerts keep matching:
#
#   job="systemd-journal"   every journal entry except the noisy units below
#   job="containers"        podman-*.service entries, with container/stream
#   job="omada-relay-file"  /var/log/omada-relay.log written by rsyslog
#
# It runs inside the Alloy instance that alloy.nix already defines (the
# nixpkgs module loads every /etc/alloy/*.alloy file). Alloy's unit is a
# DynamicUser in the systemd-journal group, so it can read the journal; the
# Omada file is world-readable.
#
# Positions live in Alloy's StateDirectory (/var/lib/private/alloy), which is
# on Forge's ephemeral root. After a reboot the journal readers start again
# from max_age (12h), and Loki drops the lines it already holds.

{ lib, ... }:

let
  lokiPushUrl = "http://127.0.0.1:3100/loki/api/v1/push";
  maxAge = "12h";

  # Units dropped from the systemd-journal job (Promtail's dropIdentifiers).
  dropUnits = [
    "systemd-logind"
    "systemd-networkd"
    "systemd-resolved"
    "systemd-timesyncd"
    "NetworkManager"
    "sshd"
  ];

  dropRules = lib.concatMapStrings
    (unit: ''

      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "${unit}\\.service"
        action        = "drop"
      }
    '')
    dropUnits;

  # rfc3339nano timestamp, stream, CRI flag, message (podman's log format).
  containerLineRegex = ''^(?P<timestamp>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z)\s+(?P<stream>stdout|stderr)\s+[FP]\s+(?P<message>.*)$'';

  omadaLineRegex = ''^\[(?P<ts>[\d.]+)\]\s+AP MAC=(?P<ap_mac>[0-9a-f:]+)\s+MAC SRC=(?P<mac_src>[0-9a-f:]+)\s+IP SRC=(?P<ip_src>[\d.]+)\s+IP DST=(?P<ip_dst>[\d.]+)\s+IP proto=(?P<proto>\d+)\s+SPT=(?P<sport>\d+)\s+DPT=(?P<dport>\d+)'';

  logsConfig = ''
    // ---------------------------------------------------------------------
    // job="systemd-journal": the whole journal, minus a few chatty units.
    // ---------------------------------------------------------------------
    loki.relabel "journal" {
      forward_to = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }
      // unit -> app / service with ".service" stripped, matching the
      // container logs and the Prometheus alert labels.
      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "([^.]+)\\.service"
        target_label  = "app"
        replacement   = "$1"
      }
      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "([^.]+)\\.service"
        target_label  = "service"
        replacement   = "$1"
      }
      rule {
        source_labels = ["__journal__hostname"]
        target_label  = "host"
      }
      rule {
        source_labels = ["__journal_priority_keyword"]
        target_label  = "level"
      }
      rule {
        source_labels = ["__journal__systemd_user_unit"]
        target_label  = "user_unit"
      }
    ${dropRules}
    }

    loki.source.journal "journal" {
      path           = "/var/log/journal"
      max_age        = "${maxAge}"
      relabel_rules  = loki.relabel.journal.rules
      labels         = {
        job         = "systemd-journal",
        host        = "forge",
        environment = "homelab",
      }
      forward_to     = [loki.write.local.receiver]
    }

    // ---------------------------------------------------------------------
    // job="containers": podman-*.service units, split into container/stream.
    // ---------------------------------------------------------------------
    loki.relabel "containers" {
      forward_to = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "podman-.*\\.service"
        action        = "keep"
      }
      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "podman-(.+)\\.service"
        target_label  = "container"
      }
      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "podman-(.+)\\.service"
        target_label  = "service"
      }
      rule {
        source_labels = ["__journal__hostname"]
        target_label  = "host"
      }
      rule {
        source_labels = ["__journal_priority_keyword"]
        target_label  = "level"
      }
    }

    loki.source.journal "containers" {
      path           = "/var/log/journal"
      max_age        = "${maxAge}"
      relabel_rules  = loki.relabel.containers.rules
      labels         = {
        job  = "containers",
        host = "forge",
      }
      forward_to     = [loki.process.containers.receiver]
    }

    loki.process "containers" {
      stage.static_labels {
        values = { environment = "homelab" }
      }
      stage.regex {
        expression = ${builtins.toJSON containerLineRegex}
      }
      stage.labels {
        values = { stream = "" }
      }
      stage.timestamp {
        source = "timestamp"
        format = "RFC3339Nano"
      }
      forward_to = [loki.write.local.receiver]
    }

    // ---------------------------------------------------------------------
    // job="omada-relay-file": Omada AP firewall logs relayed by rsyslog.
    // ---------------------------------------------------------------------
    local.file_match "omada" {
      path_targets = [{
        __path__ = "/var/log/omada-relay.log",
        job      = "omada-relay-file",
        app      = "omada",
      }]
    }

    loki.source.file "omada" {
      targets    = local.file_match.omada.targets
      forward_to = [loki.process.omada.receiver]
    }

    loki.process "omada" {
      stage.static_labels {
        values = { env = "homelab" }
      }
      // Drop any syslog header lines that may precede cleaned messages.
      stage.drop {
        source     = "message"
        expression = "^<\\d+>"
      }
      stage.regex {
        expression = ${builtins.toJSON omadaLineRegex}
      }
      stage.labels {
        values = {
          ap_mac = "",
          ip_src = "",
          ip_dst = "",
          proto  = "",
        }
      }
      stage.timestamp {
        source = "ts"
        format = "Unix"
      }
      forward_to = [loki.write.local.receiver]
    }

    loki.write "local" {
      endpoint {
        url = "${lokiPushUrl}"
        // Promtail's client settings: 1MiB batches, 1s wait, 10s timeout,
        // exponential backoff 500ms..5m for up to 20 retries.
        batch_size          = "1MiB"
        batch_wait          = "1s"
        remote_timeout      = "10s"
        min_backoff_period  = "500ms"
        max_backoff_period  = "5m"
        max_backoff_retries = 20
      }
    }
  '';
in
{
  config = {
    environment.etc."alloy/forge-logs.alloy".text = logsConfig;
  };
}

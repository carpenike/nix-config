# Restarts tailscaled when the route to the cluster's smtp-edge listener
# (10.45.10.25:2525) is dead on this host while the cluster side is fine.
# The logic and its conditions are in tailscale-watchdog.sh.
#
# Every two minutes; three failed runs in a row (about six minutes) before
# a restart, and at most one restart per half hour. Restarts are counted in
# tailscale_watchdog_restarts_total, which node-exporter exports through its
# textfile collector (monitoring.nix) for the cluster's Prometheus.
{ config, pkgs, ... }:
let
  watchdog = pkgs.writeShellApplication {
    name = "tailscale-watchdog";
    runtimeInputs = [
      config.services.tailscale.package
      config.systemd.package
      pkgs.coreutils
      pkgs.jq
    ];
    text = builtins.readFile ./tailscale-watchdog.sh;
  };
in
{
  systemd.services.tailscale-watchdog = {
    description = "Restart tailscaled if the tailnet route to the cluster's mail is dead";
    after = [ "tailscaled.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${watchdog}/bin/tailscale-watchdog";
      StateDirectory = "tailscale-watchdog";
      PrivateTmp = true;
      ProtectHome = true;
    };
  };

  systemd.timers.tailscale-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "2min";
    };
  };
}

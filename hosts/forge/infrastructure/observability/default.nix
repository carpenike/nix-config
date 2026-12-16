{ ... }:

{
  # Observability Stack - Centralized monitoring, alerting, logging, and visualization
  # This directory consolidates all observability infrastructure components:
  # - Prometheus: Metrics collection, storage, and alerting (configured in prometheus.nix)
  # - Alertmanager: Alert routing and notification delivery
  # - Grafana: moved to the k8s cluster on 2026-11-08 (carpenike/k8s-gitops#5781);
  #   its data stays on Forge for the rollback week (services/retired-to-cluster.nix)
  # - Loki: Log aggregation and storage
  # - Alloy: journal + Omada log shipping (alloy-logs.nix; replaced Promtail,
  #   which NixOS 26.11 removed) and browser telemetry (Faro RUM) -> Loki

  imports = [
    ./prometheus.nix
    ./alertmanager.nix
    ./loki.nix
    ./alloy.nix
    ./alloy-logs.nix
  ];

  # Enable the thin observability orchestrator
  # This enables Loki and configures Grafana datasources
  # All service-specific configuration is done directly in the individual *.nix files above
  modules.services.observability = {
    enable = true;
    # Prometheus is configured directly in prometheus.nix using services.prometheus
    prometheus.enable = false;
    # Grafana (and Grafana OnCall) run on the k8s cluster since 2026-11-08.
    # The orchestrator would otherwise enable the local module by default.
    grafana.enable = false;
    # Enable default stack alerts (Loki and log shipper health)
    alerts.enable = true;
  };
}

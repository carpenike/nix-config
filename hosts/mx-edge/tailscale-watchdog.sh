# shellcheck shell=bash
# Restarts tailscaled when it has lost the tailnet path to the cluster's
# mail listener. Run by tailscale-watchdog.timer (tailscale-watchdog.nix).
#
# On 2026-12-02 a tailnet policy apply left tailscaled with the subnet
# router in its netmap but not in WireGuard ("target node in netmap but
# unknown to WireGuard"). Every hand-off to 10.45.10.25:2525 timed out for
# nearly three hours until tailscaled was restarted by hand.
#
# A restart happens only when all of these hold:
#   - the TCP probe of the cluster's smtp-edge listener fails;
#   - a peer serves the route (otherwise the cluster's Connector is the
#     problem, not this host);
#   - that peer does not answer tailscale ping, even through DERP
#     (otherwise the tailnet is fine and Stalwart in the cluster is down);
#   - this was so on THRESHOLD runs in a row;
#   - the last restart was at least COOLDOWN seconds ago.

target_ip=10.45.10.25
target_port=2525
route="${target_ip}/32"
threshold=3
cooldown=1800

state_dir=${STATE_DIRECTORY:-/var/lib/tailscale-watchdog}
metrics_file=/var/lib/node_exporter/textfile_collector/tailscale_watchdog.prom

read_state() {
  local value
  value=$(cat "${state_dir}/$1" 2>/dev/null || true)
  if [[ "${value}" =~ ^[0-9]+$ ]]; then
    echo "${value}"
  else
    echo 0
  fi
}

failures=$(read_state failures)
restarts=$(read_state restarts)
last_restart=$(read_state last_restart)
probe_ok=0

finish() {
  echo "${failures}" >"${state_dir}/failures"
  echo "${restarts}" >"${state_dir}/restarts"
  echo "${last_restart}" >"${state_dir}/last_restart"

  local tmp
  tmp=$(mktemp "${metrics_file}.XXXXXX")
  cat >"${tmp}" <<EOF
# HELP tailscale_watchdog_probe_ok Whether the last TCP probe of ${target_ip}:${target_port} over the tailnet succeeded.
# TYPE tailscale_watchdog_probe_ok gauge
tailscale_watchdog_probe_ok ${probe_ok}
# HELP tailscale_watchdog_consecutive_failures Runs in a row in which the route's subnet router did not answer.
# TYPE tailscale_watchdog_consecutive_failures gauge
tailscale_watchdog_consecutive_failures ${failures}
# HELP tailscale_watchdog_restarts_total Restarts of tailscaled made by the watchdog.
# TYPE tailscale_watchdog_restarts_total counter
tailscale_watchdog_restarts_total ${restarts}
# HELP tailscale_watchdog_last_restart_timestamp_seconds When the watchdog last restarted tailscaled.
# TYPE tailscale_watchdog_last_restart_timestamp_seconds gauge
tailscale_watchdog_last_restart_timestamp_seconds ${last_restart}
EOF
  chmod 0644 "${tmp}"
  mv -f "${tmp}" "${metrics_file}"
  exit 0
}

if ! systemctl is-active --quiet tailscaled.service; then
  echo "tailscaled is not active; leaving it to systemd"
  finish
fi

# "$BASH", not "bash": the unit's PATH has no bash on it, and the probe would
# fail every run. stderr stays visible so a broken probe shows in the journal.
if timeout 5 "${BASH}" -c "exec 3<>/dev/tcp/${target_ip}/${target_port}"; then
  probe_ok=1
  failures=0
  finish
fi

router=$(tailscale status --json | jq -r --arg route "${route}" \
  '[.Peer[]? | select((.PrimaryRoutes // []) | index($route))] | first | .TailscaleIPs[0] // empty')

if [[ -z "${router}" ]]; then
  echo "${target_ip}:${target_port} unreachable and no peer serves ${route}: the cluster's Connector is down, not tailscaled here"
  failures=0
  finish
fi

if tailscale ping --until-direct=false -c 1 --timeout 5s "${router}" >/dev/null 2>&1; then
  echo "${target_ip}:${target_port} unreachable but router ${router} answers: the cluster side is down, not tailscaled here"
  failures=0
  finish
fi

failures=$((failures + 1))
echo "router ${router} for ${route} does not answer tailscale ping (${failures}/${threshold})"

if ((failures < threshold)); then
  finish
fi

now=$(date +%s)
if ((now - last_restart < cooldown)); then
  echo "last restart was $((now - last_restart))s ago; waiting out the ${cooldown}s cooldown"
  finish
fi

echo "restarting tailscaled"
systemctl restart tailscaled.service
restarts=$((restarts + 1))
last_restart=${now}
failures=0
finish

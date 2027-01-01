#!/usr/bin/env bash
# Print "true" when BASE..HEAD does nothing except re-lock Forge-only app
# inputs in flake.lock, otherwise "false".
#
# nix-build.yml uses this to leave nixpi out of app version bumps: none of
# these inputs reach nixpi's closure, so building it proves nothing about the
# bump, and a broken nixpi build would hold up Forge's deploys.
#
# The list must only name inputs that no host other than Forge uses. coachiq is
# an app input too, but it runs on nixpi, so it is deliberately absent.
# Anything unexpected (another file, another input, a changed input graph)
# prints "false", which keeps the nixpi build.
set -euo pipefail

base=${1:?usage: app-only-lock-bump.sh BASE HEAD}
head=${2:?usage: app-only-lock-bump.sh BASE HEAD}

forge_only_inputs='["whiskey-whiskey-whiskey", "marginalia", "ambit", "homelab-mcp"]'

if [[ "$(git diff --name-only "$base" "$head")" != "flake.lock" ]]; then
  echo false
  exit 0
fi

# Drop only the pinned revision of each listed input. Everything that is left,
# including those inputs' own dependencies, has to match.
without_app_pins() {
  git show "$1:flake.lock" |
    jq -S --argjson apps "$forge_only_inputs" \
      'reduce $apps[] as $app (.; del(.nodes[$app].locked))'
}

base_lock=$(without_app_pins "$base")
head_lock=$(without_app_pins "$head")

if [[ "$base_lock" == "$head_lock" ]]; then
  echo true
else
  echo false
fi

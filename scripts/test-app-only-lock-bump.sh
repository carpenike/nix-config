#!/usr/bin/env bash
# Regression test for app-only-lock-bump.sh, run against a throwaway repo.
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/app-only-lock-bump.sh"
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
cd "$workdir"

git init -q .
git config user.name test
git config user.email test@example.invalid
git config commit.gpgsign false

cat > flake.lock <<'JSON'
{"nodes": {
  "nixpkgs": {"locked": {"rev": "a"}},
  "coachiq": {"locked": {"rev": "a"}},
  "marginalia": {"locked": {"rev": "a"}},
  "whiskey-whiskey-whiskey": {"inputs": {"nixpkgs": ["nixpkgs"]}, "locked": {"rev": "a"}}
}}
JSON
echo one > other.nix
git add . && git commit -qm base
base=$(git rev-parse HEAD)

check() {
  local name=$1 want=$2 got
  git add . && git commit -qm "$name"
  got=$("$script" "$base" HEAD)
  git reset -q --hard "$base"
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: $name: want $want, got $got" >&2
    exit 1
  fi
  echo "ok: $name"
}

edit_lock() {
  jq "$1" flake.lock > flake.lock.new
  mv flake.lock.new flake.lock
}

edit_lock '.nodes["whiskey-whiskey-whiskey"].locked.rev = "b"'
check "one app input" true

edit_lock '.nodes["whiskey-whiskey-whiskey"].locked.rev = "b" | .nodes.marginalia.locked.rev = "b"'
check "two app inputs" true

edit_lock '.nodes.coachiq.locked.rev = "b"'
check "coachiq runs on nixpi" false

edit_lock '.nodes["whiskey-whiskey-whiskey"].locked.rev = "b" | .nodes.nixpkgs.locked.rev = "b"'
check "app input plus nixpkgs" false

edit_lock '.nodes["whiskey-whiskey-whiskey"].inputs.extra = "extra"'
check "app input with a new dependency" false

edit_lock '.nodes["whiskey-whiskey-whiskey"].locked.rev = "b"'
echo two > other.nix
check "app input plus another file" false

echo two > other.nix
check "no lock change" false

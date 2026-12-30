#!/usr/bin/env bash
# Build this flake's checks, or every SHARDS-th of them. Each gets a nix process of its own, which
# keeps up to 1.5 GiB per evaluated system until it's done.
#   SHARD=0 SHARDS=6 .github/run-checks.sh [--override-input nixpkgs <flake>]
set -uo pipefail
system=$(nix eval --impure --raw --expr builtins.currentSystem)
names=$(nix eval --json "$@" ".#checks.$system" --apply builtins.attrNames | jq -r '.[]') || exit 1
[[ -n $names ]] || { echo "no checks"; exit 1; }
failed=()
while read -r name; do
  echo "::group::$name"
  nix build --no-link -L "$@" ".#checks.$system.$name" < /dev/null
  status=$?
  echo "::endgroup::"
  if ((status == 0)); then echo "ok: $name"; else echo "::error::$name failed"; failed+=("$name"); fi
done < <(awk -v n="${SHARDS:-1}" -v i="${SHARD:-0}" 'NR % n == i' <<< "$names")
if ((${#failed[@]})); then
  echo "Failed: ${failed[*]}" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
  exit 1
fi

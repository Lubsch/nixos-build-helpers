#!/usr/bin/env bash
# Build this flake's checks: those named, or all, or every SHARDS-th of all. Each is evaluated by a nix
# process of its own, which exits before the build: it takes up to 1.5 GiB per evaluated system.
#   .github/run-checks.sh [--nixpkgs <flake>] [<check>...]
#   SHARD=0 SHARDS=6 .github/run-checks.sh
# For each that fails, prints how to build it and the end of its log, in CI as an annotation, which
# .github/failures.sh collects.
set -uo pipefail
args=()
if [[ ${1-} == --nixpkgs ]]; then args=(--override-input nixpkgs "$2"); shift 2; fi
system=$(nix eval --impure --raw --expr builtins.currentSystem) || exit 1
if (($#)); then
  names=$(printf '%s\n' "$@")
else
  names=$(nix eval --json "${args[@]}" ".#checks.$system" --apply builtins.attrNames | jq -r '.[]') || exit 1
  [[ -n $names ]] || { echo "no checks"; exit 1; }
  names=$(awk -v n="${SHARDS:-1}" -v i="${SHARD:-0}" 'NR % n == i' <<< "$names")
fi
flake=.
if [[ -n ${GITHUB_ACTIONS-} ]]; then flake=github:$GITHUB_REPOSITORY/$(git rev-parse HEAD); fi
log=$(mktemp)
trap 'rm -f "$log"' EXIT

build() {
  local drv
  drv=$(nix eval --raw "${args[@]}" ".#checks.$system.$1.drvPath") || return
  if [[ -e $drv ]]; then
    nix build --no-link -L "$drv^*"
  else # iets doesn't write it
    nix build --no-link -L "${args[@]}" ".#checks.$system.$1"
  fi
}

failed=()
while read -r name; do
  [[ -n $name ]] || continue
  echo "::group::$name"
  build "$name" < /dev/null 2>&1 | tee "$log"
  status=$?
  echo "::endgroup::"
  if ((status == 0)); then echo "ok: $name"; continue; fi
  failed+=("$name")
  message="nix build -L ${args[*]:+${args[*]} }$flake#checks.$system.$name"$'\n\n'$(tail -n 40 "$log" | cut -c -400)
  if [[ -n ${GITHUB_ACTIONS-} ]]; then
    message=${message//'%'/%25}
    message=${message//$'\r'/%0D}
    echo "::error title=$name::${message//$'\n'/%0A}"
  else
    printf 'FAILED: %s\n%s\n' "$name" "$message"
  fi
done <<< "$names"
if ((${#failed[@]})); then
  echo "Failed: ${failed[*]}" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
  exit 1
fi

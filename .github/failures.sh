#!/usr/bin/env bash
# What failed in a CI run, as Markdown: each failed check, how to build it and the end of its log.
# Needs no GitHub account (the logs do). Without a run, the last one that failed.
#   .github/failures.sh [<run id>]
set -euo pipefail
api() {
  curl -fsSL ${GH_TOKEN:+-H "Authorization: Bearer $GH_TOKEN"} \
    "https://api.github.com/repos/${GH_REPO:-Lubsch/nixos-build-helpers}/$1"
}
run=${1-}
if [[ -z $run ]]; then
  run=$(api "actions/runs?status=failure&per_page=1" | jq -r '.workflow_runs[0].id // empty')
  [[ -n $run ]] || { echo "No run failed."; exit; }
fi
echo "Failed in https://github.com/${GH_REPO:-Lubsch/nixos-build-helpers}/actions/runs/$run:"
jobs=$(api "actions/runs/$run/jobs?per_page=100" |
  jq -r '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out") | "\(.id) \(.name)"')
while read -r id name; do
  [[ -n $id ]] || continue
  printf '\n## %s\n' "$name"
  # The runner adds one of its own for the failed step. An issue holds 65536 characters.
  api "check-runs/$id/annotations" | jq -r '
    .[] | select(.annotation_level == "failure" and (.message | startswith("Process completed") | not))
    | if (.title // "") == "" then "\n\(.message)"
      else "\n### \(.title)\n\n````\n\(.message | if length > 5000 then .[:500] + "\n[…]\n" + .[-4500:] else . end)\n````" end'
done <<< "$jobs"

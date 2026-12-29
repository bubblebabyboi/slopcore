#!/usr/bin/env bash
# GitHub's cache has 10 GB and throws out what was not read for the longest time. This
# deletes what nobody will read: everything of pull requests that are closed, and what
# ccache kept of a commit when there is a newer one. Needs gh and `actions: write`.
set -euo pipefail
repo=repos/${GITHUB_REPOSITORY:?}
list=$(gh api --paginate "$repo/actions/caches?per_page=100&sort=created_at&direction=desc" \
  --jq '.actions_caches[] | "\(.id) \(.ref) \(.key) \(.size_in_bytes)"')
open=$(gh api --paginate "$repo/pulls?state=open&per_page=100" --jq '.[] | "refs/pull/\(.number)/merge"')
open=$open awk '
  BEGIN { n = split(ENVIRON["open"], a, "\n"); for (i = 1; i <= n; i++) is_open[a[i]] = 1 }
  { name = $3; sub(/-[0-9a-f]*$/, "", name) }
  $2 ~ /^refs\/pull\// && !($2 in is_open) || $3 ~ /^ccache-/ && seen[$2, name]++ { print; mb += $4 / 1e6 }
  { all += $4 / 1e6 }
  END { printf "%d of %d MB\n", mb, all > "/dev/stderr" }' <<< "$list" |
  while read -r id ref key _; do
    echo "delete $ref $key"
    gh api --method DELETE "$repo/actions/caches/$id" || true  # perhaps GitHub was faster
  done

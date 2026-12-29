#!/usr/bin/env bash
# GitHub's cache has 10 GB and throws out what was not read for the longest time. This
# deletes what nobody will read: everything of pull requests that are closed, and what
# ccache kept of a commit when there is a newer one. Needs gh and `actions: write`.
set -euo pipefail
repo=repos/${GITHUB_REPOSITORY:?}
# Some cache keys contain several make targets separated by spaces.
list=$(gh api --paginate "$repo/actions/caches?per_page=100&sort=created_at&direction=desc" \
  --jq '.actions_caches[] | [.id, .ref, .key, .size_in_bytes] | @tsv')
open=$(gh api --paginate "$repo/pulls?state=open&per_page=100" --jq '.[] | "refs/pull/\(.number)/merge"')
open=$open awk -F '\t' '
  BEGIN { n = split(ENVIRON["open"], a, "\n"); for (i = 1; i <= n; i++) is_open[a[i]] = 1 }
  NF {
    all += $4 / 1e6
    remove = $2 ~ /^refs\/pull\// && !($2 in is_open)
    # Strip only a full commit SHA. A job name can itself end in -0 or -1.
    if ($3 ~ /^ccache-/ && match($3, /-[0-9a-f]+$/) && RLENGTH == 41)
      if (seen[$2, substr($3, 1, RSTART - 1)]++) remove = 1
    if (remove) { print; mb += $4 / 1e6 }
  }
  END { printf "%d of %d MB\n", mb, all > "/dev/stderr" }' <<< "$list" |
  while IFS=$'\t' read -r id ref key _; do
    echo "delete $ref $key"
    gh api --method DELETE "$repo/actions/caches/$id" || true  # perhaps GitHub was faster
  done

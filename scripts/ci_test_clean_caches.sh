#!/usr/bin/env bash
# Feed the real cleanup script synthetic GitHub responses, newest first.
set -euo pipefail
cd "$(dirname "$0")/.."
run() (
  unset GH_TOKEN GITHUB_TOKEN
  export GITHUB_REPOSITORY=fixture/repo
  gh() {
    case "$3" in
      */actions/caches\?*) jq -r "$5" <<< "$caches" ;;
      */pulls\?*) jq -r "$5" <<< '[{"number":1},{"number":2}]' ;;
      DELETE) echo "removed ${4##*/}" ;;
      *) exit 2 ;;
    esac
  }
  source scripts/ci_clean_caches.sh
)

caches='{"actions_caches":[]}'
empty=$(run 2>&1)
[[ "$empty" == "0 of 0 MB" ]]

new=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
key="ccache-job-core-core-quick core-quick-fpga"
caches=$(jq -nc --arg a "$new" --arg b "$old" --arg key "$key" '[
  [1, "refs/pull/1/merge", $key + "-v0-" + $a],
  [2, "refs/pull/1/merge", $key + "-v1-" + $a],
  [3, "refs/pull/1/merge", $key + "-v0-" + $b],
  [4, "refs/pull/2/merge", $key + "-v0-" + $b],
  [5, "refs/heads/main", "ccache-job-foo-0"],
  [6, "refs/heads/main", "ccache-job-foo-1"],
  [7, "refs/heads/main", "ccache-main-" + $a],
  [8, "refs/heads/main", "ccache-main-" + $b],
  [9, "refs/pull/3/merge", "other key"]
] | {actions_caches: map({id: .[0], ref: .[1], key: .[2], size_in_bytes: 1000000})}')
# The summary on stderr can appear before or after the deletion log.
actual=$(run 2>&1 | LC_ALL=C sort)
diff -u - <(echo "$actual") <<EOF
3 of 9 MB
delete refs/heads/main ccache-main-$old
delete refs/pull/1/merge $key-v0-$old
delete refs/pull/3/merge other key
removed 3
removed 8
removed 9
EOF

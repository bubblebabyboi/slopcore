#!/usr/bin/env bash
# #430. Print a build plan or check four saved results. Neither mode runs Vivado.
set -euo pipefail
export LC_ALL=C
[[ $# == 1 ]] || { echo "usage: $0 --plan | DIR" >&2; exit 2; }
if [[ "$1" == --plan ]]; then
  cat <<'PLAN'
#!/usr/bin/env bash
# Run from a clean checkout on a Vivado host. Get owner approval before using AWS.
set -euo pipefail
out=${1:?expected a new directory for the four runs}
mkdir "$out"
commit=$(git rev-parse HEAD)
check_source() {
  [[ $(git rev-parse HEAD) == "$commit" ]]
  [[ -z $(git status --porcelain -- rtl fpga) ]]
}
run() {
  local dir=$out/$1-v$2
  check_source
  mkdir "$dir"
  F0_STRATEGY=$1 vivado -mode batch -nojournal -log "$dir/vivado.log" \
    -source fpga/f0/f0_ooc.tcl -tclargs "$dir" 3.75 "SLOP_VECTOR=$2"
  check_source
  echo "$commit" > "$dir/commit"
}
run iter 0
run iter 1
run closure 0
run closure 1
PLAN
  exit
fi

here=$(dirname "$0")
commit='' table='' paths=''
for strategy in iter closure; do
  for vector in 0 1; do
    dir=$1/$strategy-v$vector
    sha=$(cat "$dir/commit")
    if [[ ! $sha =~ ^[0-9a-f]{40}$ || ${commit:-$sha} != "$sha" ]]; then
      echo "$dir: invalid or mismatched commit" >&2
      exit 1
    fi
    commit=$sha
    result=$(awk -v strategy="$strategy" -v vector="$vector" -f "$here/vector_reports.awk" \
      "$dir"/{vivado.log,impl_util_hier.rpt,impl_timing.rpt,impl_fail_endpoints.tsv})
    table+="${result%%$'\n'*}"$'\n'
    if [[ $result == *$'\n'* ]]; then paths+="${result#*$'\n'}"$'\n'; fi
  done
done

# Only publish a table if all four runs checked out.
cat <<EOF
SoC alone, commit $commit, 3.75 ns target. Area counts the out-of-order core.

| Effort | Vector | LUTs | FFs | RAMB36 | RAMB18 | WNS (ns) | Estimated MHz | Failing endpoints |
|---|---|---|---|---|---|---|---|---|
$table
Worst reported failing setup path through each unit

| Effort | Vector | Unit | Slack (ns) | Levels | Wiring | Start | End |
|---|---|---|---|---|---|---|---|
${paths}
EOF

#!/usr/bin/env bash
# Verify the recorded F2 release and the project's licence at the build SHA.
# Offline only. A passing record does not qualify new RTL for the board.
set -euo pipefail
[[ -n ${CODEBUILD_BUILD_ID:-} && $EUID == 0 ]] || { echo "use a disposable CodeBuild worker" >&2; exit 1; }
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
[[ $# == 0 ]] || fail "evidence takes no arguments"
rev=${CODEBUILD_RESOLVED_SOURCE_VERSION:-}
[[ $rev =~ ^[0-9a-f]{40}$ && $(git rev-parse HEAD) == "$rev" ]] || fail "wrong checkout"

# Read committed blobs directly. Do not execute any code from this revision.
record=docs/evidence/f2-250mhz-release-2026-12-30
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/$record" "$work/fpga/scripts"
for file in LICENSE README.md fpga/scripts/slop-linux "$record"/{README.md,SHA256SUMS,clocks.txt,platform.txt,debian.txt}; do
  [[ $(git ls-tree "$rev" -- "$file") == 100* ]] || fail "missing regular file: $file"
  git cat-file blob "$rev:$file" >"$work/$file"
done
cd "$work"

# A new public default needs an explicit review of its own hardware record.
grep -E '^(TAG|AGFI)=' fpga/scripts/slop-linux >defaults
cmp defaults - <<'EOF' || fail "unsupported F2 release"
TAG=${SLOP_LINUX_TAG:-slop-linux-f2-250-2026-12-30}
AGFI=${SLOP_AGFI-agfi-0137d4febc74b170c}
EOF
tr '\n' ' ' <README.md | grep -F 'General Public License v3.0' >/dev/null || fail "missing GPLv3 notice"
grep -Fq 'releases/tag/slop-linux-f2-250-2026-12-30)' "$record/README.md" || fail "release tag"
grep -Fq 'agfi-0137d4febc74b170c' "$record/README.md" || fail "release image"
grep -Fq '250000231.0 Hz over 205.1 s' "$record/clocks.txt" || fail "Debian clock measurement"
grep -Fq 'PASS (LINUX_BOOT_OK)' "$record/platform.txt" || fail "platform boot"

# The console checker prints the same results live and in its final summary.
# Count the 23 distinct checks once, excluding the separate reboot test.
awk '
  /FAIL|QEMU/ { bad = 1 }
  /^Summary \(F2\):$/ { summary++; next }
  !summary { next }
  { sub(/^ +[0-9]+\.[0-9] s  /, "") }
  /^boot marker: SLOP_LINUX_BOOT_OK Debian GNU\/Linux 13 / { boot++ }
  /^logged in as slop$/ { login++ }
  /^PASS: / { sub(/^PASS: /, ""); if (passed[$0]++) bad = 1; count++ }
  /^23\/23 checks passed$/ { total++ }
  END { exit bad || summary != 1 || boot != 1 || login != 1 || count != 23 || total != 1 ||
             !passed["kernel 6.12 + Debian 13"] || !passed["cpu isa has no vectors"] ||
             !passed["systemd running, no failed units"] || !passed["make examples"] ||
             !passed["write file on pmem disk"] || !passed["poweroff"] ||
             $0 != "F2 SLOP DEBIAN CHECK PASS" }
' "$record/debian.txt" || fail "incomplete F2 Debian run"

# Pin every byte of the reviewed logs, release manifest and full GPLv3 text.
sha256sum -c - >/dev/null <<'EOF' || fail "release evidence or licence changed"
3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986  LICENSE
0dc9f004c5cc8be474db5e4004648db33b4b5cb4589f94ad6dbe962aee358c9d  docs/evidence/f2-250mhz-release-2026-12-30/SHA256SUMS
27351da481cec4e92c04d2c48da8d7077dae92e6f82fc354e4d06e0e6b548f3f  docs/evidence/f2-250mhz-release-2026-12-30/clocks.txt
67dc2e20c3ad7cd73f933f81bf67541aaede515c54f609ced5bf755f61aecf0f  docs/evidence/f2-250mhz-release-2026-12-30/platform.txt
73da05a28e7a356cb5fd9e28fa126576c7d6132c790dc0db28a30492ca18592f  docs/evidence/f2-250mhz-release-2026-12-30/debian.txt
EOF
echo 'slop-ci: F2 Debian 23/23'
echo 'slop-ci: LICENSE GPLv3'
echo 'slop-ci: PASS evidence'

#!/usr/bin/env bash
# Clean install CI starts on the Ubuntu base image with Git and sudo.
set -euo pipefail
[[ -n ${CODEBUILD_BUILD_ID:-} && $EUID == 0 ]] || { echo "use a disposable CodeBuild worker" >&2; exit 1; }
# shellcheck source=scripts/aws-ci/run.sh disable=SC1091
source /tmp/slopcore-ci.sh
[[ -f scripts/install_deps.sh && $(git rev-parse HEAD) == "$CODEBUILD_RESOLVED_SOURCE_VERSION" ]] ||
  fail "wrong checkout"
[[ -z $(command -v verilator || true) && -z $(command -v yosys || true) && ! -e deps ]] ||
  fail "worker already contains build tools"
export DEBIAN_FRONTEND=noninteractive VJOBS=1
./scripts/install_deps.sh
guard_python
# shellcheck disable=SC1091
source deps/env.sh
make test 2>&1 | tee clean.log
grep -Fxq "ALL TESTS PASS" clean.log
echo "slop-ci: PASS clean"

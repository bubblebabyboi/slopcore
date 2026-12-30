# Slopcore on AWS CodeBuild

AWS builds the exact Git commit on a fresh Ubuntu 24.04 x86-64 machine.
The native C++ controllers run on Amazon Linux. GitHub hosts the repository
and enforces the **AWS CodeBuild / PR** check. AWS starts and evaluates
the tests without a GitHub Actions runner or a developer's computer.
Eleven signed push webhooks separately check owner pushes to `main`.

[![RTL regression](https://d2d52grn2tqbsv.cloudfront.net/rtl.svg)](https://d2d52grn2tqbsv.cloudfront.net/#rtl) [![In-house core regression](https://d2d52grn2tqbsv.cloudfront.net/core.svg)](https://d2d52grn2tqbsv.cloudfront.net/#core) [![RISC-V ISA tests](https://d2d52grn2tqbsv.cloudfront.net/isa.svg)](https://d2d52grn2tqbsv.cloudfront.net/#isa) [![Architecture tests and waivers](https://d2d52grn2tqbsv.cloudfront.net/act.svg)](https://d2d52grn2tqbsv.cloudfront.net/#act) [![Debian on the AWS F2 release](https://d2d52grn2tqbsv.cloudfront.net/f2.svg)](https://d2d52grn2tqbsv.cloudfront.net/#f2) [![Project licence](https://d2d52grn2tqbsv.cloudfront.net/license.svg)](https://d2d52grn2tqbsv.cloudfront.net/#license)

| Project in us-east-1 | Work |
| --- | --- |
| [slopcore-ci-rtl](https://us-east-1.console.aws.amazon.com/codesuite/codebuild/projects/slopcore-ci-rtl/history?region=us-east-1) | RTL and host tests, generated registers and constants, C++ tools, lint, Yosys synthesis, shell syntax and cache cleanup fixture |
| [slopcore-ci-vector](https://us-east-1.console.aws.amazon.com/codesuite/codebuild/projects/slopcore-ci-vector/history?region=us-east-1) | All three PR parts of `ooo-vector` together, the vector unit bench and random programs with seeds 1 to 4. Includes the complete FPGA trap trace comparison with memory seed 197 and Verilator seed 1. |
| slopcore-ci-scalar | Full open and FPGA lists, 30 random programs on five configurations, 123 ISA tests and the smoke subset. Manual and nightly requests also run `ooo-alone`. |
| slopcore-ci-unit | Unit benches with pinned SoftFloat, the scalar AXI bridge or the vector unit |
| slopcore-ci-reference | Both quick suites, MMU-off and random programs on the reference core |
| slopcore-ci-sdk | Examples, memory range, performance counters, header and QEMU checks |
| slopcore-ci-crypto | Library answers and timing, reset tests and Linux QEMU checks |
| slopcore-ci-soc | FPGA image testbench, 16 KiB and 1 MiB L2, F2 memory map, HBM and both host cores |
| slopcore-ci-directed | Every reference and FPGA directed case with caches enabled and disabled, plus both initialization seeds |
| slopcore-ci-act | Architectural tests. The I and M smoke check runs on the reference core. Each full shard reuses its generated programs on both cores and their FPGA versions. |
| slopcore-ci-linux | Linux boot on the two cores and their FPGA versions, using the pinned images and the commit's device trees |
| slopcore-ci-debian | Debian in QEMU with the examples from the checkout. Updates an offline copy of the filesystem and verifies every file without a privileged mount. |
| slopcore-ci-formal | RAM inference, interface proofs and the full set of proofs with `LARGE=1` |
| slopcore-ci-clean | The documented installer and `make test` on the Ubuntu 24.04 base image |
| slopcore-ci-spike | Retirement trace comparisons for three core configurations in both vector settings, including the hand-written programs |
| slopcore-ci-compliance | Weekly RV64I test of the ACT harness on Sail |
| slopcore-ci-evidence | Check the F2 release records, the project licence and its notice |

## Triggers

Every three minutes the PR controller looks for ready PRs by the owner
with both branches in this repository. It checks the proposed merge SHA
and both paths of every rename in the full PR diff. The
[planner](native/pr_plan.hpp) selects at least RTL and vector. CPU changes
also select the applicable unit, scalar, reference, SDK, crypto, SoC and
proof jobs. A `full-regression` label selects all 33 regression jobs plus
any applicable clean, formal and Debian checks. A draft enters the queue
when marked ready. Forks and other authors need maintainer review and a
trusted branch. Missing or incomplete input cannot pass.

The controller stores the plan and CodeBuild IDs in DynamoDB. It retries
unaccepted submissions and verifies each build's project, resolved commit,
inputs and completion before passing the merge. Terminal results are reused
for that PR, merge and label selection. Push a fix to start another run.
A change to the base or head produces a new test merge and a fresh plan.
After adding the full label, wait for a fresh status marked `(full)` before
merging. The previous short status can remain visible until the next poll.

A separate native reporter reads the verdict every two minutes, verifies the
current parents, PR and label, and posts the required commit status on the
proposed merge. To inspect the result from the CLI for a given PR number,

```sh
repo=bubblebabyboi/slopcore
sha=$(gh api "repos/$repo/pulls/$PR" --jq .merge_commit_sha)
gh api "repos/$repo/commits/$sha/statuses" --jq '[.[] | select(.context=="AWS CodeBuild / PR")][0] | {state,description}'
```

RTL and vector run on every accepted push. Scalar, unit, reference, SDK
and crypto run with vectors off for the source, test and build paths in
`hook.sh`. SoC also runs with vectors off for changes to RTL, FPGA, sim,
testbench, software and core CI files. The vector project enables vectors.
Clean install, formal and Debian also have path filters in `hook.sh`. Each
selected Debian push tests both vector settings sequentially. Directed,
ACT and Linux run on manual and scheduled requests only.

To check a specific commit on a single worker, for example, run

```sh
aws codebuild start-build --region us-east-1 --project-name slopcore-ci-rtl \
  --source-version "$(git rev-parse HEAD)" --query build.id
```

For **Run workflow**, EventBridge invokes a private Lambda every three minutes.
It looks for the owner's first manual dispatch of an approved workflow
in this public repository. It uses the GitHub run's commit even if a branch
has since moved. It ignores forks, cancellations, reruns, requests from
before deployment and requests older than one hour. A GitHub API outage
or shared anonymous rate limit can delay or prevent discovery. Cancel an
already launched AWS job in CodeBuild.

| GitHub workflow | Extra AWS builds |
|---|---|
| RTL regression | 1 build for RTL |
| In-house core regression | 17 builds for vector and both vector settings of scalar, unit, reference, SDK, crypto, SoC, directed and ACT smoke |
| Full regression | 33 builds covering the above, eight Linux boots and seven full ACT shards |
| Clean install | 1 build on a fresh Ubuntu base image |
| Formal proofs | 1 full proof run |
| Debian in QEMU | 2 builds, one for each vector setting |

AWS requests 42 builds nightly from 01:47 UTC, independently of GitHub's
scheduler. These cover the 33 full builds plus clean install, formal,
release evidence and six Spike builds. Spike uses seeds 1 to 100, then 100 rotating seeds based
on the UTC date. GitHub rotates with the workflow run number. On Mondays
at 07:17 UTC AWS requests a separate Sail compliance run for RV64I.

The public workflow runs API omits the selected Spike seed range and Sail
extensions. Custom manual runs of those workflows stay on GitHub. GitHub
also maintains its own simulator cache. The AWS workers start fresh.
DynamoDB records the first main commit selected each
night and the accepted build IDs for two days. Retries use that commit.
The poller has one concurrent invocation and retries unaccepted requests
within the hour. Discovery uses the public API. Only the reporter reads
the GitHub credential in Secrets Manager. The PR controller, publisher,
dispatcher and workers have no such permission. AWS test results are in
CodeBuild and CloudWatch Logs. FPGA checks use testbenches. The workers
cannot flash an FPGA, create an AFI or publish a release.

## Submit a test from Linux

Build the C++17 client with a C++ compiler, GNU Make, nlohmann/json and a
TLS build of libcurl with AWS SigV4 support. Run from the repository root.
The binary uses HTTPS and needs neither the AWS CLI nor GitHub credentials.

```sh
make -f scripts/aws-ci/native/Makefile client
bin=build/aws/native/slopcore-ci
sha=$(git rev-parse HEAD)
"$bin" plan "$sha" rtl
id=$("$bin" submit "$sha" rtl)
"$bin" status "$sha" "$id"
```

`plan` works offline. For live requests use short-lived AWS credentials
in `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`.
Limit the identity to `codebuild:StartBuild` and `codebuild:BatchGetBuilds`
for the selected Slopcore project and its builds in us-east-1. Never bake
credentials into a root filesystem or bitstream. Status exits 0 for verified
success, 3 while running, 1 for a failed build and 2 on error.
An RV64 Linux target needs networking, DNS, a correct UTC clock and a CA
bundle. The 250 MHz Debian image still needs networking for live submissions.

## Live badges

[Verification status](https://d2d52grn2tqbsv.cloudfront.net/) lists the commit, UTC
run time, individual builds and evidence behind each badge. A private
Lambda refreshes the page and six SVGs every three minutes. The CDN caches
each for one minute. GitHub may cache the images longer.

The RTL badge checks the latest CodeBuild run at the current main commit.
When that lookup is unavailable it can use the last indexed RTL run.
The other badges use the latest applicable nightly or approved manual
regression on main. A push on a feature branch cannot change those results.
New runs supersede old ones even when still running. Missing jobs or
unverified output give an unknown result. The status page always identifies
the specific revision tested.

- Core requires all 17 CodeBuild runs. ISA counts require matching full
  test names and smoke results with vectors both off and on.
- ACT compares four harnesses for each of seven shards. It shows unique
  tests with vectors enabled and the number of observed waivers.
- F2 verifies the real hardware release record, including its manifest,
  clock and 23 Debian checks. To adopt another release, review and update
  the pins in `evidence.sh`. The licence check verifies the project notice
  and licence text.

CloudFront can retrieve only the public page and six SVGs from the private
S3 bucket. Build workers cannot write the results page. The publisher
can read the build ledger, CodeBuild metadata and selected logs, and
write only the seven public objects. It cannot launch jobs.

## Limits and access

Each job uses an on-demand Linux Medium worker with four vCPUs and a
30-minute queue timeout. Build timeouts range from 30 to 150 minutes
in `stack.sh`. Linux allows eight simultaneous builds, ACT nine and Spike six.
The remaining projects allow four each. Each build accrues charges for its
own runtime. Check build history after a burst of pushes as a project
can reject a build at the limit. A missing build is never a pass. Each
service role can create streams and put events only in its own 14-day log
group. There is no shared writable cache or privileged Docker mode.

## Maintain the installation

Run from the checkout root. The AWS CLI account must own the stack and
the GitHub CLI must be signed in as the repository owner to manage hooks.
Review changes to the worker before deploying. Its contents are embedded
in the stack template, so a push cannot replace the deployed build commands.

```sh
export AWS_DEFAULT_REGION=us-east-1
bash scripts/aws-ci/test.sh
bash scripts/aws-ci/act_test.sh
make -f scripts/aws-ci/native/Makefile check client
mkdir -p build/aws
bash scripts/aws-ci/stack.sh > build/aws/template.json
aws cloudformation validate-template --template-body file://build/aws/template.json
aws cloudformation deploy --stack-name slopcore-ci --capabilities CAPABILITY_IAM \
  --template-file build/aws/template.json --no-fail-on-empty-changeset
bash scripts/aws-ci/stack.sh extra > build/aws/extra.json
aws cloudformation validate-template --template-body file://build/aws/extra.json
aws cloudformation deploy --stack-name slopcore-ci-extra --capabilities CAPABILITY_IAM \
  --template-file build/aws/extra.json --no-fail-on-empty-changeset
for project in rtl vector scalar unit reference sdk crypto soc debian formal clean; do
    bash scripts/aws-ci/hook.sh "$project"
done
aws cloudformation deploy --stack-name slopcore-ci-site \
  --template-file scripts/aws-ci/site.yml --no-fail-on-empty-changeset
bucket=$(aws cloudformation describe-stack-resource --stack-name slopcore-ci-site \
  --logical-resource-id Reports --query StackResourceDetail.PhysicalResourceId --output text)
aws cloudformation deploy --stack-name slopcore-ci-native --capabilities CAPABILITY_IAM \
  --template-file scripts/aws-ci/native.yml --parameter-overrides "Bucket=$bucket"
```

### Compile and deploy the controllers

Package reviewed sources from the repository root. Set `JSON_INCLUDE` to
the parent of the installed `nlohmann` include directory. The isolated
Amazon Linux compiler runs the C++ tests and produces four small executables.
It can only read the compiler inputs and write to its own output prefix.
Change `native/dispatch.hpp` when the ACT shards change.

```sh
pkg=$(mktemp -d)
mkdir -p "$pkg/scripts/aws-ci" "$pkg/sw/act4-core" "$pkg/include" "$pkg/.github/workflows"
cp .github/workflows/formal.yml "$pkg/.github/workflows/"
cp -R scripts/aws-ci/native "$pkg/scripts/aws-ci/"
cp sw/act4-core/{suites,waivers}.txt "$pkg/sw/act4-core/"
cp -RL "${JSON_INCLUDE:-/usr/include}/nlohmann" "$pkg/include/"
(cd "$pkg" && zip -qrX source.zip scripts sw include .github)
aws s3 cp "$pkg/source.zip" "s3://$bucket/private/native/input/reviewed.zip"
build=$(aws codebuild start-build --project-name slopcore-ci-native --query build.id --output text)
```

After CodeBuild finishes, check the artifacts before deployment. Use
Bash with `set -euo pipefail` so a failed check stops the update.

```sh
src=$(aws codebuild batch-get-builds --ids "$build" --query 'builds[0]' --output json |
  jq -er 'select(.buildStatus=="SUCCEEDED")|.artifacts.location')
[[ "$src" == "arn:aws:s3:::$bucket/private/native/out/"* ]] || exit 1
aws s3 cp "s3://${src#arn:aws:s3:::}" "$pkg/tools.zip"
(cd "$pkg" && unzip -q tools.zip && shasum -a 256 -c SHA256SUMS)
bash scripts/aws-ci/triggers.sh > build/aws/triggers.json
bash scripts/aws-ci/report.sh > build/aws/reporter.json
for tool in dispatch pr publish report; do
    [[ $(unzip -Z1 "$pkg/$tool.zip") == bootstrap ]] || exit 1
    digest=$(shasum -a 256 "$pkg/$tool.zip" | cut -d' ' -f1)
    aws s3 cp "$pkg/$tool.zip" "s3://$bucket/private/$digest.zip"
    stack=$tool
    file=scripts/aws-ci/$tool.yml
    params=("Bucket=$bucket" "Digest=$digest")
    case $tool in
      dispatch) stack=triggers; file=build/aws/triggers.json
                if [[ -n ${FIRST_ACTIVATION:-} ]]; then params+=("Since=$FIRST_ACTIVATION"); fi ;;
      report) stack=reporter; file=build/aws/reporter.json ;;
      publish) ledger=$(aws cloudformation describe-stack-resource --stack-name slopcore-ci-triggers \
                  --logical-resource-id Ledger --query StackResourceDetail.PhysicalResourceId --output text)
               params+=("Ledger=$ledger") ;;
    esac
    aws cloudformation deploy --stack-name "slopcore-ci-$stack" --template-file "$file" \
      --capabilities CAPABILITY_IAM --parameter-overrides "${params[@]}" --no-fail-on-empty-changeset
done
```

For the first installation set `FIRST_ACTIVATION=$(date -u +%FT%TZ)`.
Leave it unset on updates so the dispatcher keeps its original activation
time. Configure the reporter's secret separately in Secrets Manager with
a repository credential that can read PRs and commits and write commit
statuses. Keep it out of templates, build inputs and logs. Verify the
status on a test merge before requiring `AWS CodeBuild / PR` on main.
Use the new CloudFront distribution's domain for the README badges.

The hook installer passes the project-specific webhook secret directly to
GitHub. Never log that payload. If registration fails midway, inspect both
sides. Only remove an unattached AWS webhook before retrying the installer.
To pause automatic builds, disable the webhooks in repository settings
and the EventBridge rules in `slopcore-ci-pr` and `slopcore-ci-triggers`.
To retire the installation, remove those hooks in GitHub, delete the manual
webhook on each project with `aws codebuild delete-webhook`, then delete
the reporter, PR, compiler and publisher stacks before the trigger and worker
stacks. The status credential is retained. Retire it in Secrets Manager
when it is no longer in use.
Preserve any needed logs first. Remove the publisher stack before removing
the trigger ledger. To retire the site, archive any needed records and
empty the dedicated results bucket before deleting the site stack.

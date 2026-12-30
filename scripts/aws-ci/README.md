# Slopcore on AWS CodeBuild

AWS builds the exact Git commit on a fresh Ubuntu 24.04 x86-64 machine.
Eleven projects have separate signed push webhooks on the public repository.
The filters accept branch pushes by the repository owner. Tags, fork pushes
and pull request events do not start builds. A push to a PR branch in the
repository tests the branch commit. A merge to main tests the merged commit.

Main branch on AWS · RTL ![RTL build](https://codebuild.us-east-1.amazonaws.com/badges?uuid=eyJlbmNyeXB0ZWREYXRhIjoiS2ZRVE5xM1d1bndnbG9sdWRKcEw2RkR5eVpzSnNCL3JjeVp6bmkwV0oyNUtYVk1YODVEcmZsanl3Vmc4OEN2MXlFVW02ZDFvMUovTFRhTnl1RjV4aFVJPSIsIml2UGFyYW1ldGVyU3BlYyI6Ik5Ia0pSOUlVUi8xMGl3SWciLCJtYXRlcmlhbFNldFNlcmlhbCI6MX0%3D&branch=main) · Vector ![Vector build](https://codebuild.us-east-1.amazonaws.com/badges?uuid=eyJlbmNyeXB0ZWREYXRhIjoiTHZYV29hcHE3djh1ZWVIb0VOUkNtdkQ0SnBCQmxxYzZnVmJsczg5Y2xxVkRBUmp5WWlVdFgrS29oTm5xL0hiMWpyb0VKRzJPbEY4UVMyQUp0dUNhcjBFPSIsIml2UGFyYW1ldGVyU3BlYyI6InExZURyeFE5QzVoRlNOZXciLCJtYXRlcmlhbFNldFNlcmlhbCI6MX0%3D&branch=main)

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

## Triggers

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

AWS requests 41 builds nightly from 01:47 UTC, independently of GitHub's
scheduler. These cover the 33 full builds plus clean install, formal and
six Spike builds. Spike uses seeds 1 to 100, then 100 rotating seeds based
on the UTC date. GitHub rotates with the workflow run number. On Mondays
at 07:17 UTC AWS requests a separate Sail compliance run for RV64I.

The public workflow runs API omits the selected Spike seed range and Sail
extensions. Custom manual runs of those workflows stay on GitHub. GitHub
also maintains its own simulator cache. The AWS workers start fresh.
DynamoDB records the first main commit selected each
night and the accepted build IDs for two days. Retries use that commit.
The poller has one concurrent invocation and retries unaccepted requests
within the hour. No public callback endpoint or GitHub token is needed.

These projects run independently of the GitHub Actions runner queue.
GitHub hosts the sources, dispatch records, push events and tool downloads.
The original required checks and workflows remain active. A PR label
alone does not trigger AWS. AWS results are in
CodeBuild and CloudWatch Logs. GitHub commit statuses for AWS, when present,
are snapshots. The workers have no GitHub write token. The FPGA checks run
testbenches. They cannot flash an FPGA, create an AFI or publish a release.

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
node --test scripts/aws-ci/dispatch.test.js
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
bash scripts/aws-ci/triggers.sh > build/aws/triggers.json
# On updates, keep the original activation time.
aws cloudformation deploy --stack-name slopcore-ci-triggers --capabilities CAPABILITY_IAM \
  --template-file build/aws/triggers.json --no-fail-on-empty-changeset
```

For the first deployment of the trigger stack, append
`--parameter-overrides "Since=$(date -u +%FT%TZ)"` to its deploy command.
Keep the worker stack up to date before expanding the trigger list. When
the ACT shard list changes, update `dispatch.js` and run the offline tests
against `sw/act4-core/suites.txt`.

The hook installer passes the project-specific webhook secret directly to
GitHub. Never log that payload. If registration fails midway, inspect both
sides. Only remove an unattached AWS webhook before retrying the installer.
To pause automatic builds, disable the webhooks in repository settings
and the EventBridge rule in the `slopcore-ci-triggers` stack.
To retire the installation, remove those hooks in GitHub, delete the manual
webhook on each project with `aws codebuild delete-webhook`, then delete
the trigger stack followed by `slopcore-ci-extra` and `slopcore-ci`.
Preserve any needed logs first.

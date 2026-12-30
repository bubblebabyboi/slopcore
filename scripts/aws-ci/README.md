# Slopcore on AWS CodeBuild

AWS builds the exact Git commit on a fresh Ubuntu 24.04 x86-64 machine.
Each project has a separate signed push webhook on the public repository.
The filters accept branch pushes by the repository owner. Tags, fork pushes
and pull request events do not start builds. A push to a PR branch in the
repository tests the branch commit. A merge to main tests the merged commit.

Main branch on AWS · RTL ![RTL build](https://codebuild.us-east-1.amazonaws.com/badges?uuid=eyJlbmNyeXB0ZWREYXRhIjoiS2ZRVE5xM1d1bndnbG9sdWRKcEw2RkR5eVpzSnNCL3JjeVp6bmkwV0oyNUtYVk1YODVEcmZsanl3Vmc4OEN2MXlFVW02ZDFvMUovTFRhTnl1RjV4aFVJPSIsIml2UGFyYW1ldGVyU3BlYyI6Ik5Ia0pSOUlVUi8xMGl3SWciLCJtYXRlcmlhbFNldFNlcmlhbCI6MX0%3D&branch=main) · Vector ![Vector build](https://codebuild.us-east-1.amazonaws.com/badges?uuid=eyJlbmNyeXB0ZWREYXRhIjoiTHZYV29hcHE3djh1ZWVIb0VOUkNtdkQ0SnBCQmxxYzZnVmJsczg5Y2xxVkRBUmp5WWlVdFgrS29oTm5xL0hiMWpyb0VKRzJPbEY4UVMyQUp0dUNhcjBFPSIsIml2UGFyYW1ldGVyU3BlYyI6InExZURyeFE5QzVoRlNOZXciLCJtYXRlcmlhbFNldFNlcmlhbCI6MX0%3D&branch=main)

| Project in us-east-1 | Work |
| --- | --- |
| [slopcore-ci-rtl](https://us-east-1.console.aws.amazon.com/codesuite/codebuild/projects/slopcore-ci-rtl/history?region=us-east-1) | RTL and host tests, generated registers and constants, C++ tools, lint, Yosys synthesis, shell syntax and cache cleanup fixture |
| [slopcore-ci-vector](https://us-east-1.console.aws.amazon.com/codesuite/codebuild/projects/slopcore-ci-vector/history?region=us-east-1) | All three PR parts of `ooo-vector` together, the vector unit bench and random programs with seeds 1 to 4. Includes the complete FPGA trap trace comparison with memory seed 197 and Verilator seed 1. |
| slopcore-ci-scalar | Full open and FPGA lists, 30 random programs on five configurations, 123 ISA tests and the smoke subset |
| slopcore-ci-unit | Unit benches with pinned SoftFloat, the scalar AXI bridge or the vector unit |
| slopcore-ci-reference | Both quick suites, MMU-off and random programs on the reference core |
| slopcore-ci-sdk | Examples, memory range, performance counters, header and QEMU checks |
| slopcore-ci-crypto | Library answers and timing, reset tests and Linux QEMU checks |

## Triggers

The first two projects run on every accepted push. The other five run with
vectors off for changes in the source, test and build paths in `hook.sh`.
The vector project always enables the vector unit. Each project can also
be started by exact commit with `aws codebuild start-build --region us-east-1
--project-name slopcore-ci-rtl --source-version "$(git rev-parse HEAD)"`.

For **Run workflow**, EventBridge invokes a private Lambda every three minutes.
It looks for the owner's first manual dispatch of an approved workflow
in this public repository. It uses the GitHub run's commit even if a branch
has since moved. It ignores forks, cancellations, reruns, requests from
before deployment and requests older than one hour. A GitHub API outage
or shared anonymous rate limit can delay or prevent discovery. Cancel an
already launched AWS job in CodeBuild.

| GitHub workflow | Extra AWS builds |
|---|---|
| RTL regression | RTL |
| In-house core regression | Vector plus both vector settings of the five additional projects |
| Full regression | All of the above |

AWS also requests these builds nightly from 01:47 UTC, independently of
GitHub's scheduler. DynamoDB records the accepted build IDs for two days.
The poller has one concurrent invocation and retries unaccepted requests
within the hour. No public callback endpoint or GitHub token is needed.

These two projects run independently of GitHub Actions. GitHub still hosts
the sources and delivers the push events. Keep the original PR checks and
nightly suites. They cover additional configurations, including ACT, Linux,
formal proofs and broader SoC tests. AWS results are available in
CodeBuild and CloudWatch Logs. The workers have no GitHub write token.
They cannot flash an FPGA, create an AFI or publish a release.

## Limits and access

Each job uses an on-demand Linux Medium worker with four vCPUs and a
30-minute queue timeout. Build timeouts range from 30 to 75 minutes
in `stack.sh`. Each project limits concurrency
to four builds. Check build history after a burst of pushes as a project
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
node --test scripts/aws-ci/dispatch.test.js
mkdir -p build/aws
bash scripts/aws-ci/stack.sh > build/aws/template.json
aws cloudformation validate-template --template-body file://build/aws/template.json
aws cloudformation deploy --stack-name slopcore-ci --capabilities CAPABILITY_IAM \
  --template-file build/aws/template.json --no-fail-on-empty-changeset
for project in rtl vector scalar unit reference sdk crypto; do
    bash scripts/aws-ci/hook.sh "$project"
done
bash scripts/aws-ci/triggers.sh > build/aws/triggers.json
# Supply Since on the first deployment only. Keep its value on updates.
aws cloudformation deploy --stack-name slopcore-ci-triggers --capabilities CAPABILITY_IAM \
  --template-file build/aws/triggers.json --no-fail-on-empty-changeset \
  --parameter-overrides "Since=$(date -u +%FT%TZ)"
```

The hook installer passes the project-specific webhook secret directly to
GitHub. Never log that payload. If registration fails midway, inspect both
sides. Only remove an unattached AWS webhook before retrying the installer.
To pause automatic builds, disable the webhooks in repository settings
and the EventBridge rule in the `slopcore-ci-triggers` stack.
To retire the installation, remove those hooks in GitHub, delete the manual
webhook on each project with `aws codebuild delete-webhook`, then delete
the trigger stack followed by `slopcore-ci`. Preserve any needed logs first.

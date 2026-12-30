# Slopcore on AWS CodeBuild

AWS builds the exact Git commit on a fresh Ubuntu 24.04 x86-64 machine.
Each project has a separate signed push webhook on the public repository.
The filters accept branch pushes by the repository owner. Tags, fork pushes
and pull request events do not start builds. A push to a PR branch in the
repository tests the branch commit. A merge to main tests the merged commit.

| Project in us-east-1 | Work |
| --- | --- |
| [slopcore-ci-rtl](https://us-east-1.console.aws.amazon.com/codesuite/codebuild/projects/slopcore-ci-rtl/history?region=us-east-1) | RTL and host tests, generated registers and constants, C++ tools, lint, Yosys synthesis, shell syntax and cache cleanup fixture |
| [slopcore-ci-vector](https://us-east-1.console.aws.amazon.com/codesuite/codebuild/projects/slopcore-ci-vector/history?region=us-east-1) | First third of `ooo-vector` with the vector unit enabled, including the complete FPGA trap trace comparison with memory seed 197 and Verilator seed 1 |

These two projects run independently of GitHub Actions. GitHub still hosts
the sources and delivers the push events. Keep the original PR checks and
nightly suites. They cover additional configurations, including ACT, Linux,
formal proofs and the other vector parts. AWS results are available in
CodeBuild and CloudWatch Logs. The workers have no GitHub write token.
They cannot flash an FPGA, create an AFI or publish a release.

## Limits and access

Each job uses an on-demand Linux Medium worker with four vCPUs, a 30-minute
build timeout and a 30-minute queue timeout. Each project limits concurrency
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
mkdir -p build/aws
bash scripts/aws-ci/stack.sh > build/aws/template.json
aws cloudformation validate-template --template-body file://build/aws/template.json
aws cloudformation deploy --stack-name slopcore-ci --capabilities CAPABILITY_IAM \
  --template-file build/aws/template.json --no-fail-on-empty-changeset
bash scripts/aws-ci/hook.sh rtl
bash scripts/aws-ci/hook.sh vector
```

The hook installer passes the project-specific webhook secret directly to
GitHub. Never log that payload. If registration fails midway, inspect both
sides. Only remove an unattached AWS webhook before retrying the installer.
To pause automatic builds, disable the two webhooks in repository settings.
To retire the installation, remove those hooks in GitHub, delete the manual
webhook on each project with `aws codebuild delete-webhook`, then delete
the `slopcore-ci` stack. Preserve any needed logs before deleting the stack.

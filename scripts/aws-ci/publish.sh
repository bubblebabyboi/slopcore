#!/usr/bin/env bash
# Deploy after the site and trigger stacks. No public bucket access.
set -euo pipefail
bucket=$(aws cloudformation describe-stack-resource --stack-name slopcore-ci-site --logical-resource-id Reports --query StackResourceDetail.PhysicalResourceId --output text)
ledger=$(aws cloudformation describe-stack-resource --stack-name slopcore-ci-triggers --logical-resource-id Ledger --query StackResourceDetail.PhysicalResourceId --output text)
dir=$(cd "$(dirname "$0")" && pwd)
cd "$dir"
node --test ./*.test.js
zipfile=$(mktemp -d)
trap 'rm -rf "$zipfile"' EXIT
zip -qX "$zipfile/code.zip" dispatch.js metrics.js render.js publish.js
digest=$(shasum -a 256 "$zipfile/code.zip" | cut -d' ' -f1)
aws s3 cp "$zipfile/code.zip" "s3://$bucket/private/$digest.zip" --only-show-errors
aws cloudformation deploy --stack-name slopcore-ci-publish --template-file publish.yml \
  --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset \
  --parameter-overrides "Bucket=$bucket" "Ledger=$ledger" "Digest=$digest"

#!/usr/bin/env bash
# Attach one native push webhook. Keep both the key and the URL off disk.
set -euo pipefail
set +x
repo=bubblebabyboi/slopcore
case ${1:-} in
  rtl|vector|scalar|unit|reference|sdk|crypto) project=slopcore-ci-$1 ;;
  *) echo "usage: $0 rtl|vector|scalar|unit|reference|sdk|crypto" >&2; exit 2 ;;
esac
region=us-east-1
owner=$(gh api "repos/$repo" --jq '.owner.id')
[[ $owner == 29047827 && $(gh api user --jq '.id') == "$owner" ]] || exit 1
filters=$(jq -cn --arg owner "$owner" '[[{type:"EVENT",pattern:"PUSH"},
  {type:"HEAD_REF",pattern:"^refs/heads/.+$"},
  {type:"ACTOR_ACCOUNT_ID",pattern:("^"+$owner+"$")}]]')
if [[ $1 != rtl && $1 != vector ]]; then
  # Keep the two unconditional checks for documentation and other small pushes.
  filters=$(jq -c '.[0] += [{type:"FILE_PATH",pattern:"^((rtl|sim|tb|sw|fpga|tools|regs|scripts|[.]github)/|Makefile$)"}]' <<<"$filters")
fi
build() { aws codebuild "$@" --region "$region" --output json; }
info=$(build batch-get-projects --names "$project" | jq -e '
  .projects[0] | select(.source.location=="https://github.com/bubblebabyboi/slopcore.git")
  | {hook:.webhook.payloadUrl,manual:.webhook.manualCreation}')
if [[ $(jq -r '.hook' <<<"$info") != null ]]; then
  jq -e '.manual==true' <<<"$info" >/dev/null
  hooks=$(gh api --paginate "repos/$repo/hooks?per_page=100" --slurp |
      jq -e --argjson info "$info" 'select(length>0) | [.[][] | select(.config.url==$info.hook)]')
  if jq -e 'length==1 and .[0].active and .[0].events==["push"]' <<<"$hooks" >/dev/null; then
    echo "Already attached: $project"
    exit 0
  fi
  echo "Existing CodeBuild webhook is missing or inactive on GitHub. Inspect both ends before replacing it." >&2
  exit 1
fi
# Credentials for the local CLIs stay on this machine. Only the webhook
# secret generated for this project is passed to the repository.
payload=$(build create-webhook --manual-creation --project-name "$project" --filter-groups "$filters" |
  jq -ec '.webhook | select(.manualCreation and (.secret|length>0)
       and (.payloadUrl|startswith("https://codebuild.us-east-1.amazonaws.com/")))
    | {name:"web", active:true, events:["push"],
       config:{url:.payloadUrl, secret:.secret, content_type:"json", insecure_ssl:"0"}}')
printf '%s' "$payload" |
  gh api --method POST "repos/$repo/hooks" --input - --jq '{id,active,events}'

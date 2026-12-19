#!/usr/bin/env bash
set -euo pipefail

root=$HOME/workspaces
state=$HOME/.local/state/devstation
umask 077
mkdir -p "$state"
usage() {
  cat <<'HELP'
devstation doctor
devstation repos
devstation worktree REPO BRANCH
devstation validate CHART [helm flags...]
devstation checkpoint PROJECT SUMMARY
devstation resume [PROJECT]
devstation verify PROJECT OWNER/REPO PR ARGO_APP NAMESPACE DEPLOYMENT HTTPS_URL
devstation retry PROJECT
HELP
}

case ${1:-help} in
  help|-h|--help) usage; exit ;;
  repos)
    find "$root" -mindepth 2 -maxdepth 4 \( -name node_modules -o -name .venv \) -prune -o -name .git -printf '%h\n' -prune
    exit ;;
  worktree)
    [[ $# == 3 ]] || exit 2
    git check-ref-format --branch "$3" >/dev/null
    repo=$(git -C "$2" rev-parse --show-toplevel)
    git -C "$repo" fetch origin HEAD
    git -C "$repo" worktree add -b "$3" "$root/.worktrees/${repo##*/}/$3" FETCH_HEAD
    exit ;;
  validate)
    shift
    helm lint "$@"
    helm template "$@" | kubectl apply --dry-run=client --validate=strict -f -
    exit ;;
  resume)
    if [[ $# == 1 ]]; then
      find "$state" -name '*.json' -type f -exec jq -r '[.updated,.project,.summary] | @tsv' {} + | sort -r
      exit
    fi ;;
  checkpoint|verify|retry) ;;
  *) usage >&2; exit 2 ;;
esac
project=${2:?Project name required}
[[ "$project" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || exit 2
record=$state/$project.json
if [[ $1 == resume ]]; then jq . "$record"; exit; fi
exec 8>>"$state/$project.lock"
flock -n 8 || { echo 'Project checkpoint busy' >&2; exit 1; }
scratch=$(mktemp "$state/.checkpoint.XXXXXXXX")
trap 'rm -f -- "$scratch"' EXIT
delivery=null
save() {
  jq -n --arg name "$project" --arg summary "$1" --argjson delivery "$delivery" \
    '{updated:(now|todate),project:$name,summary:$summary,delivery:$delivery}' > "$scratch"
  mv -f "$scratch" "$record"
}
if [[ $1 == checkpoint ]]; then
  if [[ -f "$record" ]]; then delivery=$(jq -c .delivery "$record"); fi
  save "${3:?Summary required}"
  exit
fi
if [[ $1 == retry ]]; then
  delivery=$(jq -ce '.delivery | select(type=="array" and length==6)' "$record")
  mapfile -t args < <(jq -r '.[]' <<< "$delivery")
  set -- verify "$project" "${args[@]}"
fi
[[ $# == 8 ]] || { usage >&2; exit 2; }
shift 2
repo=$1 pr=$2 app=$3 namespace=$4 deployment=$5 url=$6
[[ "$repo" =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ && "$pr" =~ ^[0-9]+$ ]] || exit 2
[[ "$url" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?(/[a-zA-Z0-9_./%-]*)?$ ]] || exit 2
for name in "$app" "$namespace" "$deployment"; do
  [[ "$name" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || exit 2
done
delivery=$(jq -cn '$ARGS.positional' --args "$@")
save "Waiting for PR checks"
timeout 20m gh pr checks "$pr" -R "$repo" --watch --interval 20 --fail-fast
save "Waiting for merge"
revision=$(gh pr view "$pr" -R "$repo" --json mergeCommit --jq '.mergeCommit.oid // empty')
[[ "$revision" =~ ^[a-f0-9]{40}$ ]] || { echo "PR awaiting merge. Run devstation retry $project after merge."; exit 1; }
save "Waiting for Argo CD to deploy $revision"
for attempt in {1..60}; do
  info=$(kubectl --request-timeout=10s get applications.argoproj.io "$app" -n argocd -o json)
  synced=$(jq -r '.status.sync.revision' <<< "$info")
  if jq -e '.status.sync.status=="Synced" and .status.health.status=="Healthy"' <<< "$info" >/dev/null; then
    if [[ "$synced" == "$revision" ]]; then break; fi
    if [[ "$synced" =~ ^[a-f0-9]{40}$ ]] && gh api "repos/$repo/compare/$revision...$synced" --jq .status | grep -qx ahead; then break; fi
  fi
  (( attempt < 60 )) || exit 1
  sleep 10
done
save "Checking deployment rollout"
kubectl -n "$namespace" rollout status "deployment/$deployment" --timeout=10m
save "Checking HTTPS endpoint"
curl --fail --silent --show-error --max-time 20 --retry 3 -o /dev/null -w '%{response_code}' "$url" | grep -Eq '^2[0-9]{2}$'
save "Verified $deployment at $synced"
echo "Verified $deployment at $synced"

#!/usr/bin/env bash
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work"
export PATH="$work:$PATH"
mkdir -p "$work/workspaces/example"
git init -q "$work/workspaces/example"
run() { bash scripts/gitops.sh "$@"; }
run repos | grep -Fx "$work/workspaces/example"
run checkpoint example 'Review the rollout'
run resume example | jq -e '.summary=="Review the rollout"'
if run checkpoint ../escape bad; then exit 1; fi
cat > "$work/gh" <<'SH'
#!/bin/bash
if [[ $2 == view ]]; then printf '%040d\n' 1; fi
SH
cat > "$work/kubectl" <<'SH'
#!/bin/bash
if [[ $2 == get ]]; then
  echo '{"status":{"health":{"status":"Healthy"},"sync":{"revision":"0000000000000000000000000000000000000001","status":"Synced"}}}'
fi
SH
cat > "$work/curl" <<'SH'
#!/bin/bash
echo "${HTTP_CODE:-200}"
SH
chmod +x "$work/gh" "$work/kubectl" "$work/curl"
if HTTP_CODE=503 run verify example owner/repo 42 app ns deploy https://example.org/; then exit 1; fi
run resume example | jq -e '.summary=="Checking HTTPS endpoint"'
run retry example
run resume | grep 'Verified deploy'

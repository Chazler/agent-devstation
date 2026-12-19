#!/usr/bin/env bash
set -euo pipefail

test -f /run/agent-devstation/ready
if [[ ${AGENT_DEVSTATION_VSCODE_EDITOR_ENABLED-${VSCODE_EDITOR_ENABLED-false}} == true ]]; then
  curl --fail --silent --max-time 2 http://127.0.0.1:8080/healthz >/dev/null
fi

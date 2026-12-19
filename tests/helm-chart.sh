#!/usr/bin/env bash
set -euo pipefail

chart=charts/agent-devstation
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
helm lint "$chart"
helm template agent-devstation "$chart" -f "$chart/values-trusted.yaml" > "$work/trusted.yaml"
for resource in PodMonitor PrometheusRule ConfigMap; do
  grep -q "^kind: $resource$" "$work/trusted.yaml"
done
grep -q 'localhostProfile: devstation.json' "$work/trusted.yaml"
grep -q 'expirationSeconds: 3600' "$work/trusted.yaml"
grep -q 'sizeLimit: "10Gi"' "$work/trusted.yaml"
grep -q 'sizeLimit: "1Gi"' "$work/trusted.yaml"
helm template agent-devstation "$chart" > "$work/headless.yaml"
grep -q 'kind: Deployment' "$work/headless.yaml"
grep -q 'type: Recreate' "$work/headless.yaml"
grep -q 'storage: "20Gi"' "$work/headless.yaml"
grep -q 'storage: "30Gi"' "$work/headless.yaml"
grep -q 'automountServiceAccountToken: false' "$work/headless.yaml"
grep -q 'startupProbe:' "$work/headless.yaml"
! grep -q '^kind: Service$' "$work/headless.yaml"

helm template agent-devstation "$chart" \
  --set editor.enabled=true --set editor.existingSecret=editor-password \
  --set storage.home.existingClaim=existing-home \
  --set storage.workspaces.existingClaim=existing-workspaces > "$work/editor.yaml"
grep -q '^kind: Service$' "$work/editor.yaml"
grep -q 'name: "editor-password"' "$work/editor.yaml"
grep -q 'claimName: existing-home' "$work/editor.yaml"
grep -q 'claimName: existing-workspaces' "$work/editor.yaml"
! grep -q '^kind: PersistentVolumeClaim$' "$work/editor.yaml"
if helm template agent-devstation "$chart" --set editor.enabled=true > /dev/null 2>&1; then
  echo 'The editor must require an existing password secret' >&2
  exit 1
fi

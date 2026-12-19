#!/usr/bin/env bash
set -euo pipefail

arch=$(dpkg --print-architecture)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
while read -r platform tool checksum url member; do
  [[ "$platform" == "$arch" ]] || continue
  curl -fsSL --retry 4 --max-time 240 "$url" -o "$work/download"
  echo "$checksum  $work/download" | sha256sum -c -
  if [[ "$member" == - ]]; then
    install -m755 "$work/download" "/usr/local/bin/$tool"
  else
    tar -xOzf "$work/download" "$member" > "$work/tool"
    install -m755 "$work/tool" "/usr/local/bin/$tool"
  fi
done < "$(dirname "$0")/tools.lock"
for tool in helm kubectl argocd talosctl yq kubectx kubens kustomize; do
  test -x "/usr/local/bin/$tool"
done

#!/usr/bin/env bash
set -euo pipefail

# Restrict age-based removal to disposable downloads on the dedicated cache mount.
cache=/var/cache/devstation
days=${DEVSTATION_CACHE_DAYS:-14}
[[ "$days" =~ ^[1-9][0-9]{0,3}$ ]] || exit 2
mountpoint -q "$cache" || exit 0
while true; do
  if command -v npm >/dev/null; then
    npm cache verify --cache "$cache/npm" || echo 'npm cache verification failed' >&2
  fi
  if command -v pnpm >/dev/null; then
    pnpm --store-dir "$cache/pnpm-store" store prune || echo 'pnpm cache busy' >&2
  fi
  for path in "$cache/pip/http-v2" "$cache/npm/_logs"; do
    [[ -d "$path" && $(realpath -e "$path") == "$path" ]] || continue
    find "$path" -xdev -type f -mtime "+$days" -delete || echo "Cache maintenance failed for $path" >&2
  done
  UV_CACHE_DIR="$cache/uv" uv cache prune --ci || echo 'uv cache busy or unavailable' >&2
  sleep 86400
done

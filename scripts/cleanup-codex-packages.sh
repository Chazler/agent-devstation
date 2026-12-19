#!/usr/bin/env bash
set -euo pipefail

keep_previous=${AGENT_DEVSTATION_CODEX_KEEP_PREVIOUS-2}
interval=${AGENT_DEVSTATION_CODEX_CLEANUP_INTERVAL_SECONDS-3600}

[[ "$keep_previous" =~ ^(0|[1-9][0-9]*)$ ]] || { echo 'AGENT_DEVSTATION_CODEX_KEEP_PREVIOUS must be a nonnegative integer' >&2; exit 2; }
[[ "$interval" =~ ^(0|[1-9][0-9]*)$ ]] || { echo 'AGENT_DEVSTATION_CODEX_CLEANUP_INTERVAL_SECONDS must be a nonnegative integer' >&2; exit 2; }

release_in_use() {
  local release=$1 process executable
  for process in /proc/[0-9]*; do
    executable=$(readlink "$process/exe" 2>/dev/null) || continue
    if [[ "$executable" == "$release/"* ]]; then
      return 0
    fi
  done
  return 1
}

cleanup() (
  local daemon_dir releases current release name retained=0
  daemon_dir=${CODEX_HOME:-$HOME/.codex}/packages/app-server-daemon
  [[ -d "$daemon_dir/releases" ]] || return 0
  daemon_dir=$(realpath -e -- "$daemon_dir") || return 1
  releases=$daemon_dir/releases
  # Coordinate with Codex's own installer and never follow a release symlink.
  [[ ! -L "$releases" && ! -L "$daemon_dir/install.lock" ]] || return 0
  exec 9>>"$daemon_dir/install.lock" || return 1
  flock -n 9 || return 0
  [[ -L "$daemon_dir/current" ]] || return 0
  current=$(realpath -e -- "$daemon_dir/current") || return 0
  [[ "$current" == "$releases/"* && "${current%/*}" == "$releases" && -x "$current/bin/codex" ]] || return 0

  while IFS= read -r name; do
    # Only complete, recognizable Codex release directories belong to this policy.
    [[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[[:alnum:].]+)?-(x86_64|aarch64)-unknown-linux-(musl|gnu)$ ]] || continue
    release=$releases/$name
    [[ ! -L "$release" && -d "$release" && -x "$release/bin/codex" ]] || continue
    [[ "$release" != "$current" ]] || continue
    if (( retained < keep_previous )); then
      retained=$((retained + 1))
      continue
    fi
    if [[ -f "$daemon_dir/selection-history" ]] && grep -Fxq -- "$name" "$daemon_dir/selection-history"; then
      continue
    fi
    release_in_use "$release" && continue
    # The lock also protects the current pointer during an update. Recheck it
    # before removal in case a different installer ignores that lock.
    [[ $(realpath -e -- "$daemon_dir/current") == "$current" ]] || return 0
    echo "Removing obsolete Codex daemon release $name" >&2
    rm -rf --one-file-system -- "$release" || return 1
  done < <(find "$releases" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -Vr)
)

case "${1:---once}" in
  --once) cleanup ;;
  --watch)
    if (( interval == 0 )); then exit 0; fi
    while sleep "$interval"; do
      cleanup || echo 'Codex package cleanup failed; will retry' >&2
    done
    ;;
  *) echo 'Usage: cleanup-codex-packages.sh [--once|--watch]' >&2; exit 2 ;;
esac

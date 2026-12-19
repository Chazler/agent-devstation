#!/usr/bin/env bash
set -euo pipefail

work=$(mktemp -d)
pid=
trap 'if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; rm -rf -- "$work"' EXIT
export CODEX_HOME=$work/codex
daemon=$CODEX_HOME/packages/app-server-daemon
releases=$daemon/releases
suffix=x86_64-unknown-linux-musl
cleanup=scripts/cleanup-codex-packages.sh

for version in 0.1.0 0.2.0 0.3.0 0.4.0 0.5.0 0.6.0; do
  mkdir -p "$releases/$version-$suffix/bin"
  cp /bin/sleep "$releases/$version-$suffix/bin/sleep"
  ln -s sleep "$releases/$version-$suffix/bin/codex"
done
mkdir -p "$releases/incomplete" "$releases/0.0.0-$suffix" "$CODEX_HOME/sessions"
touch "$CODEX_HOME/sessions/history" "$CODEX_HOME/auth.json"
ln -s "$releases/0.4.0-$suffix" "$daemon/current"
ln -s "$work" "$releases/0.0.1-$suffix"

# A busy installer must prevent all cleanup.
exec 8>>"$daemon/install.lock"
flock -x 8
bash "$cleanup" --once
test -d "$releases/0.1.0-$suffix"
flock -u 8
exec 8>&-

# The old release's executable remains in use even when current points elsewhere.
"$releases/0.2.0-$suffix/bin/sleep" 60 &
pid=$!
for attempt in {1..100}; do
  [[ $(readlink "/proc/$pid/exe" 2>/dev/null || true) == "$releases/0.2.0-$suffix/bin/sleep" ]] && break
  sleep 0.01
done
test "$(readlink "/proc/$pid/exe")" = "$releases/0.2.0-$suffix/bin/sleep"

echo "0.1.0-$suffix" > "$daemon/selection-history"
bash "$cleanup" --once
test -d "$releases/0.1.0-$suffix"
rm "$daemon/selection-history"
bash "$cleanup" --once
test ! -e "$releases/0.1.0-$suffix"
test ! -e "$releases/0.3.0-$suffix"
for version in 0.2.0 0.4.0 0.5.0 0.6.0; do
  test -x "$releases/$version-$suffix/bin/codex"
done
test -d "$releases/incomplete"
test -d "$releases/0.0.0-$suffix"
test -L "$releases/0.0.1-$suffix"
test -f "$CODEX_HOME/sessions/history"
test -f "$CODEX_HOME/auth.json"

kill "$pid"
wait "$pid" || true
pid=
bash "$cleanup" --once
test ! -e "$releases/0.2.0-$suffix"

# An unknown current pointer is a recoverable installer state: leave packages alone.
rm "$daemon/current"
AGENT_DEVSTATION_CODEX_KEEP_PREVIOUS=0 bash "$cleanup" --once
test -d "$releases/0.5.0-$suffix"

ln -s "$releases/0.6.0-$suffix" "$daemon/current"
AGENT_DEVSTATION_CODEX_KEEP_PREVIOUS=1 bash "$cleanup" --once
test ! -e "$releases/0.4.0-$suffix"
test -d "$releases/0.5.0-$suffix"

# Repeated runs are harmless and the watcher can be disabled or run periodically.
AGENT_DEVSTATION_CODEX_KEEP_PREVIOUS=1 bash "$cleanup" --once
AGENT_DEVSTATION_CODEX_CLEANUP_INTERVAL_SECONDS=0 bash "$cleanup" --watch
mkdir -p "$releases/0.3.0-$suffix/bin"
cp /bin/sleep "$releases/0.3.0-$suffix/bin/codex"
AGENT_DEVSTATION_CODEX_KEEP_PREVIOUS=1 AGENT_DEVSTATION_CODEX_CLEANUP_INTERVAL_SECONDS=1 bash "$cleanup" --watch &
pid=$!
for attempt in {1..30}; do
  [[ ! -e "$releases/0.3.0-$suffix" ]] && break
  sleep 0.1
done
test ! -e "$releases/0.3.0-$suffix"

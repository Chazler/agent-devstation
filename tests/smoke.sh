#!/usr/bin/env bash
set -euo pipefail

image=${IMAGE:-agent-devstation:ci}
name="devstation-smoke-$$"
cache_volume="devstation-cache-smoke-$$"
codex_name="devstation-codex-smoke-$$"
codex_volume="devstation-codex-home-smoke-$$"
workspace_volume="devstation-workspace-smoke-$$"
nested_workspace_volume="devstation-nested-workspace-smoke-$$"
nested_home_volume="devstation-nested-home-smoke-$$"
trap 'docker rm -f "$name" "$codex_name" >/dev/null 2>&1 || true; docker volume rm "$cache_volume" "$codex_volume" "$workspace_volume" "$nested_workspace_volume" "$nested_home_volume" >/dev/null 2>&1 || true' EXIT
trap 'echo "Smoke test failed at line $LINENO" >&2' ERR

wait_for_editor() {
  local editor_ready=false
  for _ in $(seq 1 180); do
    if docker exec -u dev "$name" curl -s --max-time 2 -o /dev/null http://127.0.0.1:8080/; then
      editor_ready=true
      break
    fi
    if [[ $(docker inspect -f '{{.State.Running}}' "$name") != true ]]; then
      docker logs "$name"
      return 1
    fi
    sleep 2
  done
  if [[ "$editor_ready" != true ]]; then
    docker logs "$name"
    return 1
  fi
}

wait_for_writable_node() {
  local container_name=${1:-$name}
  for _ in $(seq 1 60); do
    # npm can run before the entrypoint finishes giving dev write access.
    if docker exec -u dev "$container_name" bash -c 'npm --version >/dev/null && npx --version >/dev/null && test -w /opt/sdk/node/current/bin && test -w /opt/sdk/node/current/lib/node_modules' >/dev/null 2>&1; then
      return 0
    fi
    if [[ $(docker inspect -f '{{.State.Running}}' "$container_name") != true ]]; then
      docker logs "$container_name"
      return 1
    fi
    sleep 2
  done
  docker logs "$container_name"
  return 1
}

bash tests/codex-wrapper.sh
docker run --rm -i --entrypoint /opt/devstation/bin/python "$image" - /usr/local/bin/devstation < tests/monitor.py

# The simple Compose path retains Docker's default security filters. The
# optional sandboxed path needs the options below; test that path separately.
test "$(docker compose config --format json | jq -r '.services["agent-devstation"].security_opt // [] | length')" = 0
docker compose config --format json | jq -e '.services["agent-devstation"].volumes | any(.target == "/home/dev/workspaces")' >/dev/null
docker run --rm "$image" bash -lc 'test -x /usr/bin/bwrap'
profile=$(mktemp)
bash scripts/seccomp.sh > "$profile"
test "$(docker run --rm --security-opt seccomp="$profile" --security-opt apparmor=unconfined "$image" \
  codex sandbox -c 'sandbox_mode="read-only"' /bin/sh -lc 'cd "$HOME" && pwd -P')" = /home/dev
if docker run --rm --security-opt seccomp="$profile" --security-opt apparmor=unconfined "$image" \
  codex sandbox -c 'sandbox_mode="read-only"' /bin/sh -lc 'touch /home/dev/workspaces/codex-read-only-probe' >/dev/null 2>&1; then
  echo 'Codex read-only sandbox allowed a workspace write' >&2
  exit 1
fi

rm -f "$profile"
docker run --rm "$image" bash -ec 'kubectl version --client && helm version && kustomize version && argocd version --client && talosctl version --client && yq --version && command -v dig ip nc lsof strace pdfinfo'
# Compose can create ./workspaces as an empty root-owned bind source on Linux.
# The image must make that mount writable without taking over existing files.
docker volume create "$workspace_volume" >/dev/null
docker run --rm --mount "type=volume,src=$workspace_volume,dst=/home/dev/workspaces,volume-nocopy" --entrypoint bash "$image" -lc \
  'chown root:root /home/dev/workspaces; chmod 755 /home/dev/workspaces'
docker run --rm --mount "type=volume,src=$workspace_volume,dst=/home/dev/workspaces,volume-nocopy" "$image" bash -lc \
  'test "$HOME" = /home/dev && test -w "$HOME" && test -w /home/dev/workspaces && git init -q --bare /tmp/smoke-origin.git && git clone -q /tmp/smoke-origin.git /home/dev/workspaces/Watchtower && test -d /home/dev/workspaces/Watchtower/.git'
docker run --rm --mount "type=volume,src=$workspace_volume,dst=/home/dev/workspaces,volume-nocopy" --entrypoint bash "$image" -lc \
  'chown root:root /home/dev/workspaces'
if output=$(docker run --rm -e AGENT_DEVSTATION_UID=1234 -e AGENT_DEVSTATION_GID=1234 \
  --mount "type=volume,src=$workspace_volume,dst=/home/dev/workspaces,volume-nocopy" "$image" true 2>&1); then
  echo 'Nonempty root-owned workspace was accepted unexpectedly' >&2
  exit 1
fi
[[ "$output" == *'/home/dev/workspaces is not writable by dev'* ]] || { echo "$output" >&2; exit 1; }
docker run --rm --mount "type=volume,src=$workspace_volume,dst=/home/dev/workspaces,volume-nocopy" --entrypoint bash "$image" -lc \
  'test "$(stat -c %u /home/dev/workspaces)" = 0 && test "$(stat -c %u /home/dev/workspaces/Watchtower)" = 1000'

# The Compose layout nests a project mount under the persisted home volume.
docker volume create "$nested_home_volume" >/dev/null
docker volume create "$nested_workspace_volume" >/dev/null
docker run --rm --mount "type=volume,src=$nested_home_volume,dst=/home/dev" \
  --mount "type=volume,src=$nested_workspace_volume,dst=/home/dev/workspaces,volume-nocopy" "$image" bash -lc \
  'test "$PWD" = /home/dev/workspaces && test -w "$HOME/workspaces" && test -w "$HOME/.codex"'
# Changing the dev UID must repair the home volume without taking ownership of
# existing project files in the nested workspace mount.
docker run --rm --mount "type=volume,src=$nested_workspace_volume,dst=/home/dev/workspaces,volume-nocopy" \
  --entrypoint bash "$image" -lc \
  'mkdir -p /home/dev/workspaces/project && touch /home/dev/workspaces/project/existing && chown -R 1000:1000 /home/dev/workspaces/project && chown 1234:1234 /home/dev/workspaces'
docker run --rm -e AGENT_DEVSTATION_UID=1234 -e AGENT_DEVSTATION_GID=1234 \
  --mount "type=volume,src=$nested_home_volume,dst=/home/dev" \
  --mount "type=volume,src=$nested_workspace_volume,dst=/home/dev/workspaces,volume-nocopy" "$image" bash -lc \
  'test "$(id -u):$(id -g)" = 1234:1234 && test -w "$HOME" && test -w "$HOME/workspaces" && test "$(stat -c %u:%g "$HOME/workspaces/project/existing")" = 1000:1000'

# A home volume created by an older image can contain root-owned uv cache files
# even when the cache directory itself belongs to dev.
docker volume create "$cache_volume" >/dev/null
docker run --rm -v "$cache_volume:/home/dev" --entrypoint bash "$image" -lc \
  'mkdir -p /home/dev/.cache/uv; chown dev:dev /home/dev/.cache; touch /home/dev/.cache/uv/root-owned'
docker run --rm -v "$cache_volume:/home/dev" "$image" bash -lc \
  'test -w /home/dev/.cache/uv/root-owned && test -f /home/dev/.cache/.agent-devstation-ownership-v1'
docker run --rm -e AGENT_DEVSTATION_UID=1234 -e AGENT_DEVSTATION_GID=1234 "$image" bash -lc \
  'test "$(id -u):$(id -g)" = 1234:1234 && test -w /home/dev/.codex && test -w /home/dev/workspaces'
docker run --rm -e AGENT_DEVSTATION_UID=33 -e AGENT_DEVSTATION_GID=20 "$image" bash -lc \
  'test "$(id -u):$(id -g)" = 33:20 && test -w /home/dev/.codex && test -w /home/dev/workspaces'

docker run -d --name "$name" -e DEVSTATION_METRICS=true -e AGENT_DEVSTATION_VSCODE_EDITOR_ENABLED=false "$image" >/dev/null
for attempt in {1..30}; do
  if docker exec "$name" /usr/local/lib/agent-devstation/healthcheck.sh; then break; fi
  sleep 1
done
docker exec "$name" /usr/local/lib/agent-devstation/healthcheck.sh
sleep 3
docker exec -u dev "$name" devstation checkpoint test "Checking rollout"
docker exec -u dev "$name" devstation resume test | jq -e '.summary=="Checking rollout"'
docker exec "$name" /usr/local/lib/agent-devstation/healthcheck.sh --live
docker exec -u dev "$name" curl --retry 10 --retry-connrefused --retry-delay 1 -fsS http://localhost:9090/metrics | grep 'devstation_remote_requested 0'
docker exec -u dev "$name" bash -lc 'codex --version && claude --version && gh --version && ! command -v code-server'
# Optional tools are absent unless selected.
docker exec -u dev "$name" bash -lc \
  '! command -v docker && ! command -v dockerd && ! command -v ffmpeg && ! command -v ffprobe && test -L /opt/playwright-browsers && test -w "$PLAYWRIGHT_BROWSERS_PATH" && touch "$PLAYWRIGHT_BROWSERS_PATH/project-cache-probe"'
docker exec -u root "$name" /usr/local/lib/agent-devstation/install-playwright-browser.sh
docker exec -u dev "$name" test -f /home/dev/.cache/ms-playwright/project-cache-probe
docker exec -u dev "$name" bash -lc '
  set -euo pipefail
  codex login --help | grep -- "--device-auth" >/dev/null
  codex login --help | grep -- "--with-api-key" >/dev/null
  codex remote-control --help | grep "pair" >/dev/null
  claude auth --help | grep "login" >/dev/null
  claude --help | grep -- "--remote-control" >/dev/null
'
docker exec -u dev "$name" bash -lc 'for sdk in python pip3 node npm npx corepack dotnet java javac go gofmt rustc cargo rustup; do if command -v "$sdk" >/dev/null; then echo "Unexpected SDK command: $sdk" >&2; exit 1; fi; done'
docker exec -u dev "$name" bash -lc '! curl -s --max-time 1 -o /dev/null http://127.0.0.1:8080/'
docker rm -f "$name" >/dev/null

# The home volume retains Codex daemon state and the user's start choice, but
# its package under /opt/codex belongs to the disposable container layer. A
# recreated container must bootstrap the package and resume Remote Control.
docker volume create "$codex_volume" >/dev/null
for generation in 1 2; do
  docker run -d --name "$codex_name" -v "$codex_volume:/home/dev" "$image" >/dev/null
  if [[ "$generation" == 1 ]]; then
    docker exec -u dev "$codex_name" bash -lc '
    set -euo pipefail
    status=0
    timeout 60s codex remote-control start >/tmp/codex-remote-start.log 2>&1 || status=$?
    [[ "$status" == 0 || "$status" == 1 ]] || { cat /tmp/codex-remote-start.log; exit 1; }
    test -x /home/dev/.codex/packages/app-server-daemon/current/bin/codex
    test -S /home/dev/.codex/app-server-control/app-server-control.sock
    touch /home/dev/.codex/.agent-devstation-remote-control-enabled
  '
  else
    # This polling shell exits explicitly; use a non-login shell so Ubuntu's
    # logout hook cannot replace its success status under set -e.
    docker exec -u dev "$codex_name" bash -c '
      set -euo pipefail
      for _ in $(seq 1 60); do
        test -S /home/dev/.codex/app-server-control/app-server-control.sock && exit 0
        sleep 1
      done
      exit 1
    '
    docker logs "$codex_name" 2>&1 | grep 'Resuming Codex Remote Control' >/dev/null
  fi
  docker rm -f "$codex_name" >/dev/null
done

if docker run --rm -e AGENT_DEVSTATION_SDK_NODE=24.x "$image" true >/dev/null 2>&1; then
  echo 'Version syntax accepted .x unexpectedly' >&2
  exit 1
fi
if docker run --rm -e AGENT_DEVSTATION_VSCODE_EDITOR_ENABLED=true "$image" true >/dev/null 2>&1; then
  echo 'Editor started without a password unexpectedly' >&2
  exit 1
fi
if output=$(docker run --rm -e AGENT_DEVSTATION_PLAYWRIGHT_CHROMIUM_ENABLED=true \
  -e PLAYWRIGHT_BROWSERS_PATH=/tmp/project-browsers "$image" true 2>&1); then
  echo 'Shared Chromium accepted a conflicting browser cache unexpectedly' >&2
  exit 1
fi
[[ "$output" == *'PLAYWRIGHT_BROWSERS_PATH must be /opt/playwright-browsers'* ]] || { echo "$output" >&2; exit 1; }

# Match the single workstation deployed by the homelab chart.
docker run -d --name "$name" --shm-size=1g \
  -e AGENT_DEVSTATION_SDK_PYTHON=3.14 -e AGENT_DEVSTATION_SDK_NODE=24 \
  -e AGENT_DEVSTATION_PLAYWRIGHT_CHROMIUM_ENABLED=true \
  -e AGENT_DEVSTATION_VSCODE_EDITOR_ENABLED=true -e AGENT_DEVSTATION_VSCODE_PASSWORD=smoke-only-password \
  "$image" >/dev/null

wait_for_editor
wait_for_writable_node
docker logs "$name" 2>&1 | grep -F 'Found code-server 4.151.0; already installed'
docker exec -u dev "$name" code-server --version | grep -F '4.151.0 '
docker exec -i -u dev "$name" bash -s < tests/sdk-functional.sh
docker exec -i -u dev "$name" bash -s < tests/playwright-functional.sh
docker exec -u dev "$name" bash -lc 'curl -s -D - -o /dev/null http://127.0.0.1:8080/ | grep -qi "Location: ./login"'
docker exec -u dev "$name" bash -lc 'curl -s -c /tmp/editor-cookie -o /dev/null -d password=smoke-only-password http://127.0.0.1:8080/login; curl -s -b /tmp/editor-cookie -D - -o /dev/null http://127.0.0.1:8080/ | grep -qi "Location: ./?folder=/home/dev/workspaces"'

# A hard interruption can leave extraction files beside an otherwise complete
# editor installation. Startup must clear them without downloading again.
docker exec -u root "$name" mkdir -p /opt/.agent-devstation-code-server-staging
before=$(docker logs "$name" 2>&1 | grep -c '^Installing ' || true)
echo 'Restarting with installed SDKs and editor'
docker restart "$name" >/dev/null
wait_for_editor
after=$(docker logs "$name" 2>&1 | grep -c '^Installing ' || true)
[[ "$before" == "$after" ]] || { echo 'Restart downloaded an SDK or editor again' >&2; exit 1; }
docker exec -u dev "$name" test ! -e /opt/.agent-devstation-code-server-staging
docker logs "$name" 2>&1 | grep '^Removing incomplete code-server download$' >/dev/null
docker logs "$name" 2>&1 | grep '^Found code-server .*; already installed$' >/dev/null

# A failed download can leave the current path without a working command. The
# next start must repair it instead of entering a permanent restart loop.
docker exec -u root "$name" mv /opt/sdk/node/current/bin/npm /opt/sdk/node/current/bin/npm.incomplete
docker restart "$name" >/dev/null
wait_for_writable_node
docker logs "$name" 2>&1 | grep '^Removing incomplete node installation$' >/dev/null

# An interrupted install can also leave a version directory before the
# current link is created. Startup must clear that partial directory.
docker exec -u root "$name" rm /opt/sdk/node/current
docker restart "$name" >/dev/null
wait_for_writable_node
repairs=$(docker logs "$name" 2>&1 | grep -c '^Removing incomplete node installation$')
[[ "$repairs" -ge 2 ]] || { echo 'Missing-current recovery did not clear the partial SDK' >&2; exit 1; }

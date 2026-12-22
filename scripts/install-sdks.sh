#!/usr/bin/env bash
set -euo pipefail

# Container writable layers are discarded on Compose recreation. A normal restart
# keeps this layer, so matching installs are reused without a network request.
sdk_root=/opt/sdk

fetch() {
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 "$@"
}

valid_version() {
  local name=$1 version=$2
  if [[ "$name" == java ]]; then
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,3}$ ]]
  else
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]
  fi
}

requested_prefix() {
  printf '%s' "$1"
}

matches() {
  local actual=$1 requested
  requested=$(requested_prefix "$2")
  [[ "$actual" == "$requested" || "$actual" == "$requested".* ]]
}

installed_version() {
  local name=$1
  [[ -e "$sdk_root/$name/current" ]] || return 1
  case "$name" in
    python) [[ -x "$sdk_root/python/current/bin/python3" && -x "$sdk_root/python/current/bin/pip3" ]] || return 1
      "$sdk_root/python/current/bin/python3" -c 'import platform; print(platform.python_version())' ;;
    # Corepack is optional: official Node.js releases stopped bundling it in v25.
    node) [[ -x "$sdk_root/node/current/bin/node" && -x "$sdk_root/node/current/bin/npm" && -x "$sdk_root/node/current/bin/npx" && -x "$sdk_root/node/current/bin/pnpm" ]] || return 1
      "$sdk_root/node/current/bin/node" --version | sed 's/^v//' ;;
    dotnet) [[ -x "$sdk_root/dotnet/current/dotnet" ]] || return 1
      "$sdk_root/dotnet/current/dotnet" --version ;;
    java) [[ -x "$sdk_root/java/current/bin/java" && -x "$sdk_root/java/current/bin/javac" ]] || return 1
      "$sdk_root/java/current/bin/java" -version 2>&1 | sed -nE '1s/.*version "([0-9.]+).*/\1/p' ;;
    go) [[ -x "$sdk_root/go/current/bin/go" && -x "$sdk_root/go/current/bin/gofmt" ]] || return 1
      "$sdk_root/go/current/bin/go" version | sed -nE 's/.* go([0-9.]+) .*/\1/p' ;;
    rust) [[ -x "$sdk_root/rust/current/bin/rustc" && -x "$sdk_root/rust/current/bin/cargo" && -x "$sdk_root/rust/current/bin/rustup" ]] || return 1
      "$sdk_root/rust/current/bin/rustc" --version | awk '{print $2}' ;;
  esac
}

install_python() {
  UV_PYTHON_BIN_DIR=/tmp/devstation-python-bin uv python install --install-dir "$sdk_root/python" "$(requested_prefix "$1")"
  local interpreter target
  interpreter=$(uv python find --managed-python --system "$(requested_prefix "$1")")
  target=$(dirname "$(dirname "$(readlink -f "$interpreter")")")
  ln -s "$target" "$sdk_root/python/current"
  ln -sf python3 "$sdk_root/python/current/bin/python"
  # This copy is the container's selected global Python, not uv's own tool
  # environment. Permit pip in it just as with a conventional /opt install.
  rm -f "$("$sdk_root/python/current/bin/python3" -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')/EXTERNALLY-MANAGED"
  "$sdk_root/python/current/bin/python3" -m ensurepip --upgrade
}

install_node() {
  local version arch
  version=$(fetch https://nodejs.org/dist/index.json | jq -r --arg p "$(requested_prefix "$1")" '[.[].version | ltrimstr("v") | select(. == $p or startswith($p + "."))][0] // empty')
  [[ -n "$version" ]] || { echo "No Node.js release matches $1" >&2; return 1; }
  arch=$(dpkg --print-architecture)
  [[ "$arch" == amd64 ]] && arch=x64
  mkdir -p "$sdk_root/node/$version"
  fetch "https://nodejs.org/dist/v${version}/node-v${version}-linux-${arch}.tar.xz" -o /tmp/devstation-node.tar.xz
  tar -xJf /tmp/devstation-node.tar.xz --strip-components=1 -C "$sdk_root/node/$version"
  rm /tmp/devstation-node.tar.xz
  ln -s "$version" "$sdk_root/node/current"
  npm install -g --prefix "$sdk_root/node/current" --ignore-scripts --no-audit --no-fund npm@12.2.3 pnpm@12.30.1
}

install_dotnet() {
  local version=$1
  fetch https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  mkdir -p "$sdk_root/dotnet/current"
  if [[ "$version" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    local channel
    channel=$(requested_prefix "$version")
    [[ "$channel" == *.* ]] || channel="$channel.0"
    /bin/bash /tmp/dotnet-install.sh --channel "$channel" --install-dir "$sdk_root/dotnet/current" --no-path
  else
    /bin/bash /tmp/dotnet-install.sh --version "$version" --install-dir "$sdk_root/dotnet/current" --no-path
  fi
  rm /tmp/dotnet-install.sh
}

install_java() {
  local major arch link upper last
  major=${1%%.*}
  arch=$(dpkg --print-architecture)
  [[ "$arch" == amd64 ]] && arch=x64
  [[ "$arch" == arm64 ]] && arch=aarch64
  mkdir -p "$sdk_root/java/$1"
  if [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    fetch "https://api.adoptium.net/v3/binary/latest/${major}/ga/linux/${arch}/jdk/hotspot/normal/eclipse" -o /tmp/devstation-java.tar.gz
  else
    # The API's exact version endpoint requires a Maven-style range. Filter
    # its results because the range can also contain a four-part update.
    last=${1##*.}
    upper="${1%.*}.$((10#$last + 1))"
    link=$(fetch "https://api.adoptium.net/v3/assets/version/%5B${1}%2C${upper}%29?architecture=${arch}&image_type=jdk&os=linux&release_type=ga&vendor=eclipse&page_size=20" \
      | jq -r --arg version "$1" '[.[] | select((.version_data.openjdk_version | split("+")[0] | split("-")[0]) == $version) | .binaries[] | .package.link][0] // empty')
    [[ -n "$link" ]] || { echo "No Java release matches $1" >&2; return 1; }
    fetch "$link" -o /tmp/devstation-java.tar.gz
  fi
  tar -xzf /tmp/devstation-java.tar.gz --strip-components=1 -C "$sdk_root/java/$1"
  rm /tmp/devstation-java.tar.gz
  ln -s "$1" "$sdk_root/java/current"
}

install_go() {
  local version arch
  version=$(fetch 'https://go.dev/dl/?mode=json&include=all' | jq -r --arg p "$(requested_prefix "$1")" '[.[].version | ltrimstr("go") | select(. == $p or startswith($p + "."))][0] // empty')
  [[ -n "$version" ]] || { echo "No Go release matches $1" >&2; return 1; }
  arch=$(dpkg --print-architecture)
  mkdir -p "$sdk_root/go/$version"
  fetch "https://go.dev/dl/go${version}.linux-${arch}.tar.gz" -o /tmp/devstation-go.tar.gz
  tar -xzf /tmp/devstation-go.tar.gz --strip-components=1 -C "$sdk_root/go/$version"
  rm /tmp/devstation-go.tar.gz
  ln -s "$version" "$sdk_root/go/current"
}

install_rust() {
  local toolchain=$1
  # rustup has no major-only release channel. Its stable channel supplies the
  # current major, and the post-install version check rejects a mismatch.
  [[ "$toolchain" =~ ^[0-9]+$ ]] && toolchain=stable
  mkdir -p "$CARGO_HOME" "$RUSTUP_HOME"
  fetch https://sh.rustup.rs -o /tmp/rustup-init.sh
  HOME=/root sh /tmp/rustup-init.sh -y --no-modify-path --profile default --default-toolchain "$toolchain"
  rm /tmp/rustup-init.sh
}

declare -A requests=(
  [python]="${AGENT_DEVSTATION_SDK_PYTHON-${SDK_PYTHON-}}"
  [node]="${AGENT_DEVSTATION_SDK_NODE-${SDK_NODE-}}"
  [dotnet]="${AGENT_DEVSTATION_SDK_DOTNET-${SDK_DOTNET-}}"
  [java]="${AGENT_DEVSTATION_SDK_JAVA-${SDK_JAVA-}}"
  [go]="${AGENT_DEVSTATION_SDK_GO-${SDK_GO-}}"
  [rust]="${AGENT_DEVSTATION_SDK_RUST-${SDK_RUST-}}"
)

for name in python node dotnet java go rust; do
  version=${requests[$name]}
  [[ -z "$version" ]] && continue
  valid_version "$name" "$version" || { echo "Invalid AGENT_DEVSTATION_SDK_${name^^} version: $version" >&2; exit 2; }
done

for name in python node dotnet java go rust; do
  version=${requests[$name]}
  if [[ -z "$version" ]]; then
    if [[ -e "$sdk_root/$name" || -L "$sdk_root/$name" ]]; then
      echo "Uninstalling $name (not selected)"
      rm -rf -- "$sdk_root/$name"
    else
      echo "$name not selected; not installed"
    fi
    continue
  fi
  # A binary can report its version before the rest of an archive is extracted.
  # Treat only a fully verified installation as reusable after a restart.
  complete_marker="$sdk_root/$name/.agent-devstation-complete"
  current=''
  if [[ -f "$complete_marker" ]]; then
    current=$(installed_version "$name" || true)
  fi
  if [[ -n "$current" ]] && matches "$current" "$version"; then
    echo "Found $name $current; already installed"
    continue
  fi
  if [[ -e "$sdk_root/$name" || -L "$sdk_root/$name" ]]; then
    if [[ -n "$current" ]]; then
      echo "Uninstalling $name $current (requested $version)"
    else
      echo "Removing incomplete $name installation"
    fi
    rm -rf -- "$sdk_root/$name"
  fi
  echo "Installing $name $version"
  "install_$name" "$version"
  if ! current=$(installed_version "$name"); then
    echo "Could not verify $name $version installation: required SDK commands are missing or unusable" >&2
    exit 1
  fi
  matches "$current" "$version" || { echo "$name installed $current, expected $version" >&2; exit 2; }
  touch "$complete_marker"
  echo "$name $current ready"
done

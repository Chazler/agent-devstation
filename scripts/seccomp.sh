#!/usr/bin/env bash
# Resolve Docker-specific conditions into an OCI profile for the chart's capabilities.
set -euo pipefail
arch=${1:-$(dpkg --print-architecture)}
case "$arch" in
  amd64) abi=SCMP_ARCH_X86_64 ;;
  arm64) abi=SCMP_ARCH_AARCH64 ;;
  *) exit 2 ;;
esac
source_file=$(mktemp)
trap 'rm -f "$source_file"' EXIT
curl -fsSL --retry 3 https://raw.githubusercontent.com/moby/profiles/8c7b0d245fcc96dcb12ded02e1c2a976933cda90/seccomp/default.json -o "$source_file"
echo "3320527d4568265ac97a077609b1bfd4cfd0d789eeb9239b7e094b1526675406  $source_file" | sha256sum --quiet -c -
jq --arg arch "$arch" --arg abi "$abi" '
  del(.archMap) | .architectures = [$abi] |
  .syscalls |= map(
    select(.includes.caps == null) |
    select(.includes.arches == null or (.includes.arches | index($arch))) |
    select((.excludes.arches // [] | index($arch)) == null) |
    del(.includes,.excludes,.comment)
  ) |
  .syscalls += [{action:"SCMP_ACT_ALLOW",names:[
    "clone","unshare","setns","mount","umount2","pivot_root","chroot","sethostname","mount_setattr"
  ]}]' "$source_file"

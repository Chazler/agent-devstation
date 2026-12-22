#!/usr/bin/env bash
set -euo pipefail

python3 -c 'import ssl, sys; assert sys.version_info[:2] == (3, 14); print(ssl.OPENSSL_VERSION)'
python3 -m pip --version
python --version
pip3 --version
node -e 'if (process.arch !== "x64" || process.versions.node.split(".")[0] !== "24") process.exit(1)'
[[ $(npm --version) == 12.2.3 ]]
[[ $(npx --version) == 12.2.3 ]]
[[ $(pnpm --version) == 12.30.1 ]]
for tool in kubectx kubens dotnet java go rustc; do
  if command -v "$tool" >/dev/null; then
    echo "Unexpected tool in the homelab image: $tool" >&2
    exit 1
  fi
done

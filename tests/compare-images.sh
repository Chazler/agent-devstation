#!/usr/bin/env bash
# Use one DB snapshot for both images. Only aggregate counts go into public CI logs.
set -euo pipefail
candidate=${1:?local candidate tag}
baseline=${2:?baseline image with digest}
[[ $baseline =~ @sha256:[0-9a-f]{64}$ ]]
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fsSL --retry 3 --max-time 180 https://github.com/aquasecurity/trivy/releases/download/v0.77.0/trivy_0.77.0_Linux-64bit.tar.gz -o trivy.tar.gz
echo 'c9504e6ff8184b91e8e7266c84ad8538f76347f1e5488e07cb083855883cd9a6  trivy.tar.gz' | sha256sum --check
tar -xzf trivy.tar.gz trivy
export TRIVY_CACHE_DIR="$work/cache"
args=(--quiet --disable-telemetry --skip-version-check --timeout 15m --platform linux/amd64 --scanners vuln)
./trivy image "${args[@]}" --download-db-only
./trivy image "${args[@]}" --download-java-db-only
./trivy version
docker image inspect "$candidate" --format 'Candidate image ID {{.Id}}'
scan() {
  ./trivy image "${args[@]}" --skip-db-update --skip-java-db-update --image-src "$1" \
    --severity HIGH,CRITICAL --format json --output "$3.json" "$2"
  jq -e '(.Results | length) > 0 and (.Metadata.OS.Family == "ubuntu")' "$3.json" >/dev/null
}
scan remote "$baseline" before
scan docker "$candidate" after
python3 - <<'PY'
import collections
import json

def counts(name):
    with open(name + ".json") as report:
        rows = [v for r in json.load(report)["Results"] for v in r.get("Vulnerabilities", [])]
    print(name, "raw", collections.Counter(v["Severity"] for v in rows))
    fixed = {(v["Severity"], v["VulnerabilityID"], v["PkgName"], v["InstalledVersion"])
             for v in rows if v.get("FixedVersion")}
    print(name, "fixable unique", collections.Counter(x[0] for x in fixed))
    print(name, "fixable by package", collections.Counter(x[2] for x in fixed))
    print(name, "unfixed Critical", collections.Counter(v["PkgName"] for v in rows
          if v["Severity"] == "CRITICAL" and not v.get("FixedVersion")))
    return {x[:3] for x in fixed}

before = counts("before")
after = counts("after")
print("Fixable advisory/package pairs removed", len(before - after), "added", len(after - before))
PY

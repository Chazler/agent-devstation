#!/opt/devstation/bin/python -I
"""Single-user DevStation diagnostics and Remote Control recovery."""
import json
import os
import shutil
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from websockets.exceptions import WebSocketException
from websockets.sync.client import unix_connect

home = Path.home()
codex = Path(os.environ.get("CODEX_HOME", home / ".codex"))
intent = codex / ".agent-devstation-remote-control-enabled"
socket = codex / "app-server-control/app-server-control.sock"
heartbeat = Path("/run/agent-devstation/monitor/heartbeat")
metrics = {}


def remote_status():
    if not socket.is_socket():
        return "offline"
    try:
        with unix_connect(str(socket), open_timeout=3, close_timeout=1) as client:
            client.send(json.dumps({"id": 1, "method": "initialize", "params": {
                "clientInfo": {"name": "devstation", "version": "1.0"},
                "capabilities": {"experimentalApi": True}}}))
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                reply = json.loads(client.recv(timeout=3))
                if "error" in reply:
                    return "unknown"
                if reply.get("id") == 1:
                    client.send(json.dumps({"method": "initialized"}))
                    client.send(json.dumps({"method": "remoteControl/status/read", "id": 2}))
                elif reply.get("id") == 2:
                    status = reply["result"]["status"]
                    return status if status in ("connected", "connecting", "disabled", "errored") else "unknown"
    except (OSError, WebSocketException, ValueError, KeyError, TypeError, AttributeError):
        return "unknown"
    return "unknown"


def check(*command, timeout=10):
    try:
        return subprocess.run(command, timeout=timeout, stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def volumes():
    for label, path in [("home", home), ("workspaces", home / "workspaces"),
                        ("cache", Path("/var/cache/devstation")), ("tmp", Path("/tmp"))]:
        if path.is_dir():
            usage = shutil.disk_usage(path)
            yield label, usage.used / max(1, usage.used + usage.free)


def sandbox():
    return check("codex", "sandbox", "-c", 'sandbox_mode="read-only"', "/bin/true")


def doctor():
    status = remote_status()
    print("Remote Control", status, "(requested)" if intent.exists() else "(optional)")
    good = not intent.exists() or status == "connected"
    for label, ratio in volumes():
        print(f"{label:20} {ratio:.0%} used")
        good &= ratio < 0.9
    checks = {"Codex sandbox": sandbox(), "GitHub": check("gh", "auth", "status"),
              "Toolchain": all(shutil.which(x) for x in
                              "kubectl helm kustomize kubectx kubens argocd talosctl yq jq".split())}
    if os.getenv("KUBECONFIG") or (home / ".kube/config").exists():
        for label, args in [("Kubernetes", ["get", "--raw=/version"]),
                            ("Argo CD applications", ["get", "applications.argoproj.io", "-n", "argocd"]),
                            ("Longhorn volumes", ["get", "volumes.longhorn.io", "-n", "longhorn-system"])]:
            checks[label] = check("kubectl", "--request-timeout=5s", *args)
    for name in ("node", "pnpm", "python3", "uv", "gh"):
        print(f"{name:20}", shutil.which(name) or "missing")
    for label, passed in checks.items():
        print(f"{label:20}", "OK" if passed else "FAILED")
    print("Checkpoints", home / ".local/state/devstation")
    return int(not (good and all(checks.values())))


class Metrics(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(3)

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        body = "".join(f"devstation_{key} {value}\n" for key, value in metrics.copy().items()).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def recover():
    # Invoke the native start so a concurrent user stop cannot recreate the intent file.
    native = "/opt/codex/packages/standalone/current/bin/codex"
    try:
        result = subprocess.run([native, "remote-control", "start"], capture_output=True,
                                text=True, timeout=45, errors="replace")
    except (OSError, subprocess.TimeoutExpired):
        return "runtime"
    if result.returncode == 0:
        return "started"
    message = (result.stdout + result.stderr).lower()
    for category, terms in {"quota": ("usage limit", "rate limit", "429"),
                            "authentication": ("login", "sign in", "unauthorized", "401"),
                            "storage": ("no space left", "disk full"),
                            "sandbox": ("bubblewrap", "user namespaces")}.items():
        if any(term in message for term in terms):
            return category
    return "runtime"


def monitor():
    if os.getenv("DEVSTATION_METRICS") == "true":
        server = HTTPServer(("0.0.0.0", 9090), Metrics)
        threading.Thread(target=server.serve_forever, daemon=True).start()
    failures = 0
    previous = None
    misses = 0
    next_retry = next_probe = 0
    while True:
        now = time.monotonic()
        heartbeat.touch()
        wanted = intent.exists()
        status = remote_status()
        metrics.update(remote_requested=int(wanted), remote_connected=int(status == "connected"),
                       monitor_timestamp_seconds=int(time.time()))
        for name, ratio in volumes():
            metrics[f'storage_used_ratio{{volume="{name}"}}'] = round(ratio, 5)
        if now >= next_probe:
            metrics["sandbox_ready"] = int(sandbox())
            next_probe = now + 600
        if status != previous:
            print("Remote Control", status, flush=True)
            previous = status
        misses = misses + 1 if wanted and status in ("offline", "errored", "disabled") else 0
        if not wanted or status == "connected":
            failures = next_retry = 0
        elif misses >= 2 and now >= next_retry and intent.exists():
            result = recover()
            failures += 1
            delay = min(1800, 30 * 2 ** min(failures, 6))
            if result in ("authentication", "quota"):
                delay = 1800
            next_retry = time.monotonic() + delay
            key = 'recovery_total{result="' + result + '"}'
            metrics[key] = metrics.get(key, 0) + 1
            print(f"Remote recovery {result}, next retry in {delay}s if needed", flush=True)
        metrics["consecutive_retries"] = failures
        time.sleep(30)


if __name__ == "__main__":
    if sys.argv[1:] == ["monitor"]:
        monitor()
    elif sys.argv[1:] == ["doctor"]:
        sys.exit(doctor())
    else:
        os.execv("/usr/local/lib/agent-devstation/gitops.sh", ["devstation", *sys.argv[1:]])

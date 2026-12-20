"""One launchd tick for the existing Mac mini managed stack. Never provision a DB."""
import json
import os
from pathlib import Path
import subprocess
import time
from urllib.parse import urlsplit

ROOT = Path.home() / ".local/share/roamorrow/managed-watch"
DOCKER = ["docker", "--context", "colima"]
PREFIX = "roamorrow-candidate-"
LOCAL = "http://127.0.0.1:4447"


def run(*args, timeout=12):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        if p.returncode == 0:
            return p.stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        pass
    return None


def ready(origin):
    for path in ("/readyz", "/auth/v1/settings"):
        raw = run("curl", "--noproxy", "*", "-fsS", "--max-time", "8", origin + path)
        try:
            data = json.loads(raw or "null")
        except ValueError:
            return False
        if not isinstance(data, dict):
            return False
        if path == "/readyz":
            if data.get("status") != "ready":
                return False
        elif data.get("account_provider") != "roamorrow" or data.get("private_server") is not False:
            return False
    return True


def check(origin, previous, now):
    result = {"time": now, "actions": []}
    if run(*DOCKER, "info", "--format", "{{.ServerVersion}}") is None:
        result["docker"] = "offline"
        if (Path.home() / ".colima/default/colima.yaml").is_file() and run("colima", "status") is None:
            result["actions"].append("start-colima")
            run("colima", "start", timeout=180)
        return result

    for service in ("db", "agent-worker", "api"):
        name = PREFIX + service + "-1"
        fmt = ('{{index .Config.Labels "com.docker.compose.project"}} '
               '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} '
               '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}')
        fields = (run(*DOCKER, "inspect", "-f", fmt, name) or "").split()
        if len(fields) != 4 or fields[:2] != ["roamorrow-candidate", service]:
            result[service] = "missing-or-mismatched"
            continue
        status, health = fields[2:]
        if status in ("exited", "created"):
            result[service] = "starting"
            result["actions"].append("start-" + service)
            run(*DOCKER, "start", name, timeout=45)
            continue
        if status != "running":
            result[service] = status
            continue
        if service == "db":
            result[service] = health
            continue
        if service == "api":
            if result["db"] != "healthy":
                result[service] = "waiting-for-db"
                continue
            ok = ready(LOCAL)
        else:
            # A missing peer token must be rejected. No model request or chat is sent.
            probe = ('fetch("http://127.0.0.1:4368/v1/companion/run",'
                     '{signal:AbortSignal.timeout(4000)}).then(r=>console.log(r.status))')
            ok = run(*DOCKER, "exec", name, "node", "-e", probe) == "401"
        result[service] = "healthy" if ok else "failed"
        failures, last = service + "_failures", service + "_restart"
        result[failures] = 0 if ok else previous.get(failures, 0) + 1
        result[last] = previous.get(last, 0)
        # Never bounce the database, or restart a healthy API for a tunnel failure.
        if result[failures] >= 3 and now - result[last] >= 600:
            result["actions"].append("restart-" + service)
            result[last] = now
            run(*DOCKER, "restart", name, timeout=100)
    result["https"] = "healthy" if ready(origin) else "failed"
    return result


def main():
    os.umask(0o077)
    if (ROOT / "paused").exists():
        return
    origin = (ROOT / "origin").read_text().strip()
    url = urlsplit(origin)
    if url.scheme != "https" or url.port != 8443 or origin != f"https://{url.hostname}:8443":
        raise ValueError("Invalid managed origin")
    state = ROOT / "status.json"
    previous = json.loads(state.read_text()) if state.exists() else {}
    result = check(origin, previous, int(time.time()))
    tmp = state.with_suffix(".tmp")
    tmp.write_text(json.dumps(result) + "\n")
    tmp.replace(state)
    keys = ["db", "agent-worker", "api", "https"]
    if result["actions"] or any(previous.get(k) != result.get(k) for k in keys + ["docker"]):
        log = ROOT / "changes.jsonl"
        if log.exists() and log.stat().st_size > 1024 * 1024:
            log.replace(log.with_suffix(".previous"))
        with log.open("a") as stream:
            print(json.dumps(result), file=stream)
    if any(result.get(k) != "healthy" for k in keys):
        raise SystemExit(1)


if __name__ == "__main__":
    main()

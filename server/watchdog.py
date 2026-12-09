#!/usr/bin/env python3
"""Every 5 min (systemd timer): check SakuVision + atvloadly, alert #logs on change only."""
import json, time, urllib.request
from pathlib import Path

STATE = Path.home() / ".sakuvision" / "watchdog.json"
HOOK = json.loads((Path.home() / ".config/saku-discord/webhooks.json").read_text())["logs"]


def get(url):
    try:
        with urllib.request.urlopen(url, timeout=10) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except Exception as e:
        return 0, str(e).encode()


def post(text):
    req = urllib.request.Request(HOOK, data=json.dumps({"username": "SakuVision", "content": text}).encode(),
                                 headers={"Content-Type": "application/json", "User-Agent": "sakuvision"})
    urllib.request.urlopen(req, timeout=10)


checks = {}
code, body = get("http://127.0.0.1:18790/health")
ok = code == 200 and json.loads(body or b"{}").get("ok")
checks["server"] = (ok, "SakuVision server (glasses bridge) is DOWN - systemd should restart it; "
                        "check `journalctl --user -u sakuvision`.")
code, body = get("http://127.0.0.1:5533/healthcheck")
checks["atvloadly"] = (code == 200, f"atvloadly reports an expired app or is down (HTTP {code}). "
                                    "The SakuVision iPhone app may have stopped opening.")

prev = json.loads(STATE.read_text()) if STATE.exists() else {}
now = {}
for k, (good, msg) in checks.items():
    p = prev.get(k, {"good": True, "since": time.time(), "alerted": False})
    if good:
        if not p["good"] and p.get("alerted"):
            post(f"Recovered: {k} is healthy again.")
        now[k] = {"good": True, "since": time.time(), "alerted": False}
    else:
        since = p["since"] if not p["good"] else time.time()
        alerted = p.get("alerted", False)
        if not alerted and time.time() - since >= 600:   # down 10+ min (2 checks) before alerting
            post("SakuVision watchdog: " + msg)
            alerted = True
        now[k] = {"good": False, "since": since, "alerted": alerted}
STATE.write_text(json.dumps(now))

# Uptime Kuma push monitors (ids 27/28): every run pushes up or down
try:
    import urllib.parse
    toks = json.loads((Path.home() / ".sakuvision" / "kuma-push.json").read_text())
    for k, (good, msg) in checks.items():
        q = urllib.parse.urlencode({"status": "up" if good else "down", "msg": "OK" if good else msg[:200]})
        get(f"http://127.0.0.1:3001/api/push/{toks[k]}?{q}")
except Exception:
    pass

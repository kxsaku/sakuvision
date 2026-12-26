#!/usr/bin/env python3
"""Keep the sideloaded iPhone apps signed (Dec 18 2026). Runs every 5 min (systemd user timer).

Why: atvloadly's nightly "refresh" runs PlumeImpactor in refresh mode ("Skip signing while in
refresh mode"): it only pushes a new provisioning profile to the phone. The app keeps the
profile it was signed with (SakuVision's /health profileDaysLeft reads that one), and it is not
proven that iOS honours the pushed profile alone. So this guard does a FULL re-sign + install
(atvloadly POST /api/apps/<id>/reinstall, same IPA, same build) when an app's own signature
has less than RESIGN_BEFORE_H hours left.

Rules:
- atvloadly can only install while the phone is on Wi-Fi (any Wi-Fi + Tailscale; he carries a
  Wi-Fi puck, so a DERP relay path does not mean cellular). It just tries: on cellular the
  attempt stops at "manual tunnel port not found" in ~25 s without touching the app.
- A reinstall closes the app for about a minute. With more than URGENT_H hours left it waits
  until SakuVision has been quiet for IDLE_S; below that it goes anyway.
- One install at a time, never while atvloadly is already installing; retry at most every
  RETRY_S per app.
- Failures go to Discord #logs; a message for Brandon is spoken on the glasses the next time
  the phone app is connected (pending_say), at most once per event.

`python3 resign_guard.py status` prints state; `run` (default) does one pass.
"""
import json
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

ATV = "http://127.0.0.1:5533"
SV = "http://127.0.0.1:18790"
STATE = Path.home() / ".sakuvision" / "resign-guard.json"
TOKEN = (Path.home() / ".sakuvision" / "token").read_text().strip()
HOOKS = Path.home() / ".config/saku-discord/webhooks.json"
LIFE_H = 7 * 24                  # free Apple ID signature lifetime
RESIGN_BEFORE_H = 36
URGENT_H = 8
IDLE_S = 10 * 60
RETRY_S = 20 * 60
INSTALL_TIMEOUT_S = 6 * 60
APPS = {1: "SakuVision", 2: "SakuApps"}


def now():
    return time.time()


def iso(ts):
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%d %H:%M UTC")


def http(method, url, body=None, headers=None, timeout=20):
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Content-Type": "application/json", **(headers or {})})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or b"{}")


def load():
    if STATE.exists():
        return json.loads(STATE.read_text())
    # Seed (Dec 18 2026): last FULL signs from atvloadly app.log (refresh-mode runs excluded).
    return {"apps": {"1": {"signed_at": datetime(2026, 12, 11, 18, 27, 40, tzinfo=timezone.utc).timestamp()},
                     "2": {"signed_at": datetime(2026, 12, 13, 10, 5, 40, tzinfo=timezone.utc).timestamp()}},
            "pending_say": []}


def save(st):
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(st, indent=1))
    tmp.replace(STATE)


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


def discord(text):
    try:
        hook = json.loads(HOOKS.read_text())["logs"]
        http("POST", hook, {"username": "SakuVision", "content": text[:1900]},
             {"User-Agent": "sakuvision-resign-guard"})
    except Exception as e:
        log(f"discord failed: {type(e).__name__}")


def sv_health():
    try:
        return http("GET", SV + "/health", timeout=8)
    except Exception:
        return {}


def atv_installing():
    try:
        if http("GET", ATV + "/api/apps/installing").get("data"):
            return True
    except Exception:
        return True
    r = subprocess.run(["docker", "logs", "--since", "4m", "atvloadly"], capture_output=True, text=True)
    logs = r.stdout + r.stderr
    starts = logs.count("Start installing ipa")
    ends = logs.count("Installing ipa success") + logs.count("Installing ipa failed")
    return starts > ends


def _ts(s):
    return datetime.strptime(s[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc).timestamp()


def track_new_apps(st, apps):
    """Any atvloadly app we have not seen (e.g. app 3 YouTube+, Dec 18 2026) is tracked from its
    install, which is a full sign. Apps deleted from atvloadly are dropped."""
    ids = {str(a["ID"]) for a in apps}
    for a in apps:
        k = str(a["ID"])
        if k not in st["apps"] and a.get("enabled", True):
            st["apps"][k] = {"signed_at": _ts(a.get("installed_date") or a["refreshed_date"]),
                             "name": a.get("ipa_name")}
            log(f"now tracking app {k} ({a.get('ipa_name')}), installed {iso(st['apps'][k]['signed_at'])}")
        if k in st["apps"]:
            st["apps"][k]["name"] = a.get("ipa_name") or st["apps"][k].get("name")
    for k in [k for k in st["apps"] if k not in ids]:
        log(f"app {k} is no longer in atvloadly - dropped")
        del st["apps"][k]


def note_external_installs(st, apps):
    """A new build installed by another session (source build changed) is also a full sign."""
    for a in apps:
        k = str(a["ID"])
        if k not in st["apps"]:
            continue
        bid = (a.get("source") or {}).get("build_id")
        e = st["apps"][k]
        if e.get("build_id") and bid and bid != e["build_id"]:
            t = datetime.strptime(a["refreshed_date"][:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
            e["signed_at"] = max(e["signed_at"], t.timestamp())
            log(f"app {k}: new build {bid} installed by someone else, counted as signed {iso(e['signed_at'])}")
        if bid:
            e["build_id"] = bid


def reinstall(app_id, name):
    started = now()
    http("POST", f"{ATV}/api/apps/{app_id}/reinstall", {})
    log(f"reinstall {name} requested")
    while now() - started < INSTALL_TIMEOUT_S:
        time.sleep(5)
        out = subprocess.run(["docker", "logs", "--since", f"{int(now() - started) + 5}s", "atvloadly"],
                             capture_output=True, text=True)
        text = out.stdout + out.stderr
        if f"Installing ipa success: {name}" in text:
            return None
        if f"Installing ipa failed: {name}" in text:
            line = [l for l in text.splitlines() if "Installing ipa failed" in l][-1]
            return line.split("Installing ipa failed:", 1)[1].strip()[:300]
    return "no result within 6 minutes"


def speak_pending(st):
    if not st.get("pending_say"):
        return
    try:
        import websocket  # websocket-client
        ws = websocket.create_connection(f"ws://127.0.0.1:18790/dash/ws?token={TOKEN}", timeout=15)
        ws.recv()  # hello
        if not sv_health().get("clients"):
            ws.close()
            return
        text = " ".join(st["pending_say"])
        ws.send(json.dumps({"t": "speak", "text": text}))
        time.sleep(2)
        ws.close()
        log(f"spoken on glasses: {text}")
        st["pending_say"] = []
    except Exception as e:
        log(f"speak failed: {type(e).__name__}: {e}")


def run():
    st = load()
    try:
        apps = http("GET", ATV + "/api/apps")["data"]
    except Exception as e:
        log(f"atvloadly unreachable: {e}")
        return
    track_new_apps(st, apps)
    note_external_installs(st, apps)
    h = sv_health()
    # SakuVision reports its own embedded-profile days; trust it when it is lower.
    if h.get("profileDaysLeft") is not None and h.get("clients"):
        live = now() + float(h["profileDaysLeft"]) * 86400 - LIFE_H * 3600
        if live < st["apps"]["1"]["signed_at"] - 6 * 3600:
            st["apps"]["1"]["signed_at"] = live
    due = []
    for k, e in st["apps"].items():
        left_h = (e["signed_at"] + LIFE_H * 3600 - now()) / 3600
        e["expires"] = iso(e["signed_at"] + LIFE_H * 3600)
        if left_h < RESIGN_BEFORE_H:
            due.append((left_h, int(k)))
    due.sort()
    speak_pending(st)
    if not due:
        save(st)
        return
    left_h, app_id = due[0]
    name = st["apps"][str(app_id)].get("name") or APPS.get(app_id, f"app {app_id}")
    e = st["apps"][str(app_id)]
    if now() - e.get("last_try", 0) < RETRY_S:
        save(st)
        return
    last_turn = max([r.get("at", 0) for r in h.get("recent", [])] or [0])
    if left_h > URGENT_H and h.get("clients") and now() - last_turn < IDLE_S:
        log(f"{name}: {left_h:.1f} h left, waiting for SakuVision to be quiet")
        save(st)
        return
    if atv_installing():
        log("atvloadly is busy installing - next pass")
        save(st)
        return
    e["last_try"] = now()
    save(st)
    err = reinstall(app_id, name)
    st = load() if STATE.exists() else st
    e = st["apps"][str(app_id)]
    if err is None:
        was_warned = e.get("warned_wifi") or e.get("warned_fail")
        e.update(signed_at=now(), fails=0, warned_wifi=False, warned_fail=False,
                 expires=iso(now() + LIFE_H * 3600))
        e.pop("last_error", None)
        log(f"{name} re-signed, good until {e['expires']}")
        # drop spoken warnings about this app that are now out of date
        st["pending_say"] = [m for m in st.get("pending_say", []) if not m.startswith(f"{name} on your iPhone stops")]
        if was_warned:
            discord(f"SakuVision re-sign guard: {name} is re-signed, good until {e['expires']}. Nothing to do.")
        if e.pop("announce", False):
            st["pending_say"].append(f"{name} is re-signed and good until {e['expires']}.")
    else:
        e["fails"] = e.get("fails", 0) + 1
        e["last_error"] = err
        log(f"{name} re-sign FAILED: {err}")
        if "Wi-Fi" in err or "tunnel" in err:     # phone not on Wi-Fi: normal, just try again later
            if left_h < URGENT_H and not e.get("warned_wifi"):
                msg = (f"{name} on your iPhone stops opening in about {max(left_h, 0):.0f} hours unless it is "
                       "re-signed, and that needs the phone on Wi-Fi with Tailscale on and unlocked for a "
                       "minute. It re-signs by itself as soon as it can reach the phone.")
                discord("SakuVision re-sign guard: " + msg)
                st["pending_say"].append(msg)
                e["warned_wifi"] = True
            save(st)
            return
        if e["fails"] == 3 or (left_h < URGENT_H and not e.get("warned_fail")):
            e["warned_fail"] = left_h < URGENT_H or e.get("warned_fail", False)
            discord(f"SakuVision re-sign guard: re-signing {name} failed ({err}). "
                    f"{left_h:.0f} h left; retrying every {RETRY_S // 60} min while the phone is on Wi-Fi.")
    save(st)


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "run"
    if cmd == "status":
        print(json.dumps(load(), indent=1))
    elif cmd == "announce":          # speak a done-message for app N after its next success
        st = load()
        st["apps"][sys.argv[2]]["announce"] = True
        save(st)
    else:
        run()

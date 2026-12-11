"""Homelab facts for the morning brief: overnight updates, what needs Brandon, timesheet failures,
app-install renewal failures, network security, overnight incidents still open. Read-only:
local files, read-only SQLite, GET/_search requests. Each part only returns something worth saying."""
from __future__ import annotations

import base64
import datetime as dt
import json
import re
import sqlite3
import ssl
import time
import urllib.request
from pathlib import Path
from zoneinfo import ZoneInfo

PT = ZoneInfo("America/Los_Angeles")
H = Path.home()
DASH = H / ".saku-dashboard"
_ctx = ssl.create_default_context(); _ctx.check_hostname = False; _ctx.verify_mode = ssl.CERT_NONE


def _get(url: str, headers: dict | None = None, data: bytes | None = None, timeout=8):
    req = urllib.request.Request(url, data=data, headers=headers or {}, method="POST" if data else "GET")
    return json.loads(urllib.request.urlopen(req, timeout=timeout, context=_ctx).read())


def updates(since: float) -> dict | None:
    """Last night's update run (driver state + its status line)."""
    st = json.loads((DASH / "update-chain-driver-state.json").read_text())
    if (st.get("ended") or st.get("started") or 0) < since:
        return None
    status = None
    for line in reversed((DASH / "update-chain-driver.log").read_text(errors="replace").splitlines()[-400:]):
        if "status posted:" in line:
            status = line.split("status posted:", 1)[1].strip()
            break
    out = {"result": "finished" if st.get("event") == "complete" else "stopped before finishing"}
    if st.get("last_errors"):
        out["problems"] = st["last_errors"]          # {host: reason}
    if status:
        out["status"] = status                       # done=6 pending=1 waiting=5 paused=0 blocking=[...]
    if (st.get("consec_pauses") or 0) >= 3:
        out["stuck_nights"] = st["consec_pauses"]    # the driver itself calls this "needs you"
    out["note"] = ("Hosts left 'waiting' are normal: the chain continues tomorrow night. Only stuck_nights "
                   "or a host error that repeats needs him.")
    return out


def needs_you() -> list:
    out = []
    try:
        a = json.loads((DASH / "vuln_approvals.json").read_text())
        waiting = [v for v in a.values() if v.get("status") in ("pending", "posted")]
        if waiting:
            out.append({"what": f"{len(waiting)} security update(s) waiting for your approval in Discord",
                        "items": [f"{v.get('pkg')} on {v.get('host')}" for v in waiting[:5]]})
    except Exception:
        pass
    try:
        st = _autoheal("/api/autoheal/status")
        for k, m in (st.get("monitors") or {}).items():
            if m.get("enabled") is False:
                continue
            if m.get("state") == "failed" and not (m.get("repairing") or m.get("repair_in_progress")):
                out.append({"what": f"{m.get('name') or k} is down and auto-heal could not fix it",
                            "detail": str((m.get("details") or {}).get("message") or "")[:100]})
    except Exception:
        pass
    return out


def _autoheal(path: str):
    key = (DASH / "internal_api.key").read_text().strip()
    return _get("http://127.0.0.1:5555" + path, {"X-Internal-Key": key})


def overnight_incidents(since: float) -> dict | None:
    """Incidents since last evening: how many, and any still open (open ones need him)."""
    try:
        ses = _autoheal("/api/autoheal/sessions?limit=50")
        ses = ses.get("sessions", ses) if isinstance(ses, dict) else ses
    except Exception:
        return None
    recent, still_open = 0, []
    for s in ses or []:
        t = s.get("started_at")
        try:
            ts = dt.datetime.fromisoformat(str(t).replace("Z", "+00:00"))
            ts = ts.replace(tzinfo=dt.timezone.utc) if ts.tzinfo is None else ts
        except Exception:
            continue
        if ts.timestamp() < since:
            continue
        recent += 1
        if s.get("status") not in ("resolved", "closed", "done", "reaped"):
            still_open.append(f"{s.get('trigger_monitor')}: {str(s.get('trigger_error') or '')[:80]}")
    if not recent:
        return None
    return {"incidents_overnight": recent, "still_open": still_open,
            "note": "Self-fixed incidents: one short phrase at most. Open ones: say what is affected."}


def timesheet(now: dt.datetime) -> list:
    """SakuTime fill runs for the last 3 days whose LATEST attempt failed."""
    db = H / ".sakutime" / "sakutime.db"
    c = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
    dates = [(now.date() - dt.timedelta(days=i)).isoformat() for i in range(0, 4)]
    out = []
    for site, date, result, msg in c.execute(
            f"""select site, date, result, message from runs r where kind='fill' and date in ({','.join('?'*4)})
                and id=(select max(id) from runs where site=r.site and date=r.date and kind='fill')""", dates):
        if result in ("failed", "mismatch"):
            out.append({"site": {"ukg": "UKG (V2X pay)", "deltek": "Deltek (CACI billing)"}.get(site, site),
                        "date": date, "result": result, "why": (msg or "")[:140]})
    c.close()
    return out


def app_installs(now: dt.datetime) -> list:
    """Only failures: a renewal that failed, or a signature running out within 2 days."""
    d = _get("http://127.0.0.1:5533/api/apps")
    out = []
    for a in d.get("data") or []:
        exp = a.get("expiration_date")
        try:
            e = dt.datetime.fromisoformat(str(exp).replace("Z", "+00:00"))
            left_h = (e - now.astimezone(dt.timezone.utc)).total_seconds() / 3600
        except Exception:
            left_h = None
        name = re.sub(r"\.ipa$", "", a.get("ipa_name") or "app")
        if a.get("refreshed_result") is False:
            out.append({"app": name, "problem": "its automatic renewal failed",
                        "expires_in_hours": round(left_h) if left_h is not None else None,
                        "fix_hint": "usually the phone was off home Wi-Fi; on Wi-Fi it retries"})
        elif left_h is not None and left_h < 48:
            out.append({"app": name, "problem": f"expires in {max(0, round(left_h))} hours and has not renewed"})
    return out


def security(since: float) -> dict | None:
    """Wazuh: automatic blocks and real Suricata alerts since last evening (known harmless ones left out)."""
    env = (DASH / ".env").read_text()
    def ev(k, d=None):
        m = re.search(rf"^{k}=(.*)$", env, re.M)
        return m.group(1).strip().strip('"\'') if m else d
    user, pw = ev("VR_IDX_USER", "admin"), ev("VR_IDX_PASS")
    if not pw:
        return None
    auth = {"Authorization": "Basic " + base64.b64encode(f"{user}:{pw}".encode()).decode(),
            "Content-Type": "application/json"}
    t0 = dt.datetime.fromtimestamp(since, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    q = {"size": 50, "sort": [{"timestamp": "desc"}], "_source": ["timestamp", "rule.id", "rule.level",
         "rule.description", "data.srcip", "data.src_ip", "data.command", "agent.name"],
         "query": {"bool": {"filter": [{"range": {"timestamp": {"gte": t0}}}],
                            "should": [{"match": {"rule.groups": "active_response"}},
                                       {"bool": {"filter": [{"prefix": {"rule.id": "1009"}},
                                                            {"range": {"rule.level": {"gte": 10}}}]}}],
                            "minimum_should_match": 1}}}
    r = _get("https://192.168.10.155:9200/wazuh-alerts-*/_search", auth, json.dumps(q).encode(), timeout=10)
    blocks, alerts = set(), {}
    for h in r.get("hits", {}).get("hits", []):
        s = h["_source"]; data = s.get("data") or {}; rule = s.get("rule") or {}
        src = data.get("srcip") or data.get("src_ip") or ""
        if src in ("192.168.10.199",):                     # the fake test attacker from Nov 19
            continue
        if data.get("command") == "add":
            blocks.add(src)
        elif str(rule.get("id", "")).startswith("1009"):
            desc = rule.get("description") or ""
            if "192.168.10.114" in desc or src == "192.168.10.114":   # docker-host's own scans: harmless
                continue
            alerts[desc[:90]] = alerts.get(desc[:90], 0) + 1
    if not blocks and not alerts:
        return None
    return {"blocked_addresses": sorted(blocks)[:5], "blocked_count": len(blocks),
            "intrusion_alerts": [{"what": k, "times": v} for k, v in alerts.items()][:5],
            "note": "Unknown-device detection is not built, so never claim 'no new devices'."}


def gather(now: dt.datetime | None = None) -> tuple[dict, list]:
    now = now or dt.datetime.now(PT)
    # "overnight" = since 6 PM yesterday
    since = (now - dt.timedelta(days=1)).replace(hour=18, minute=0, second=0, microsecond=0).timestamp()
    facts, errors = {}, []
    for name, fn in (("overnight_updates", lambda: updates(since)),
                     ("needs_you", needs_you),
                     ("overnight_incidents", lambda: overnight_incidents(since)),
                     ("timesheet_failed", lambda: timesheet(now)),
                     ("app_install_problems", lambda: app_installs(now)),
                     ("network_security", lambda: security(since))):
        try:
            v = fn()
            if v:
                facts[name] = v
        except Exception as e:
            errors.append(f"{name} unreadable ({type(e).__name__})")
    return facts, errors


if __name__ == "__main__":
    f, e = gather()
    print(json.dumps(f, indent=1, ensure_ascii=False)); print("errors:", e)

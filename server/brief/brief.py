"""Morning brief for SakuVision (Brandon, Dec 11 2026).

gather() collects FACTS from local sources (no guessing) and decides what is worth saying today;
the voice Claude only turns the result into speech. Nothing here writes to any of the sources.
State of what was already said lives in ~/.sakuvision/brief-state.json so nothing repeats
(grades, emails, date reminders, trip welcomes); problems that still need him are repeated.

Brandon's choices (Dec 11): school (graded work grouped + congrats, what's due), calendar
(Nextcloud + Google, only real plans; reminders at sensible times; welcome back from trips),
important email overnight (Gmail x2 + Proton), overnight updates, things that need him,
timesheet only if it failed, app install only if renewing failed, network security, weather
only when unusual. NOT: SakuClips, when-to-leave, Plex requests, milestones. 1-2 minutes spoken.
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import re
import sqlite3
import ssl
import time
import urllib.request
from pathlib import Path
from zoneinfo import ZoneInfo

PT = ZoneInfo("America/Los_Angeles")
HOME = Path.home()
STATE_FILE = HOME / ".sakuvision" / "brief-state.json"
GOOGLE_FILE = HOME / ".sakuvision" / "brief-google.json"
SAKULEARN_DB = HOME / ".sakulearn" / "sakulearn.db"
NC_URL = "https://nextcloud.saku.local:9447/remote.php/dav/calendars/brandon/personal/"
NC_PW_FILE = HOME / ".sakuvision" / "secrets" / "nextcloud-apppw"
HOME_LATLON = (34.05, -118.24)   # Los Angeles; overridden by gather(latlon=...)

_ssl_noverify = ssl.create_default_context()
_ssl_noverify.check_hostname = False
_ssl_noverify.verify_mode = ssl.CERT_NONE


# ── state ─────────────────────────────────────────────────────────────────
def load_state() -> dict:
    try:
        s = json.loads(STATE_FILE.read_text())
    except Exception:
        s = {}
    for k in ("grades_told", "emails_told", "reminders_told", "trips_told", "notes_told"):
        s.setdefault(k, [])
    s.setdefault("course_scores", {})
    return s


def save_state(s: dict) -> None:
    # keep the lists from growing forever
    for k in ("grades_told", "emails_told", "reminders_told", "trips_told", "notes_told"):
        s[k] = s[k][-800:]
    STATE_FILE.write_text(json.dumps(s, indent=1))


def _key(*parts) -> str:
    return hashlib.sha1("|".join(str(p) for p in parts).encode()).hexdigest()[:16]


def _pt(ts_iso: str | None) -> dt.datetime | None:
    if not ts_iso:
        return None
    try:
        if len(ts_iso) == 10:
            return dt.datetime.fromisoformat(ts_iso).replace(tzinfo=PT)
        return dt.datetime.fromisoformat(ts_iso.replace("Z", "+00:00")).astimezone(PT)
    except Exception:
        return None


def _when(d: dt.datetime, now: dt.datetime, all_day=False) -> str:
    """'today at 10 AM', 'tomorrow', 'Saturday', 'Tuesday Dec 23'."""
    days = (d.date() - now.date()).days
    day = "today" if days == 0 else "tomorrow" if days == 1 else "yesterday" if days == -1 else \
        d.strftime("%A") if 1 < days < 7 else d.strftime("%A %b %-d")
    if all_day:
        return day
    t = d.strftime("%-I:%M %p").replace(":00 ", " ")
    return f"{day} at {t}"


# ── school (SakuLearn) ────────────────────────────────────────────────────
def school(state: dict, now: dt.datetime) -> tuple[dict | None, list]:
    """Returns (facts, commit) where commit lists state changes to apply once it has been said."""
    if not SAKULEARN_DB.exists():
        return None, []
    c = sqlite3.connect(f"file:{SAKULEARN_DB}?mode=ro", uri=True, timeout=5)
    courses = {r[0]: _course_name(r[1], r[2]) for r in c.execute(
        "select id, name, code from courses where excluded=0 and completed_at is null")}
    courses = {k: v for k, v in courses.items() if re.search(r"\d", v)}   # drop 'Career Center' etc.
    if not courses:
        return None, []
    q = ",".join("?" * len(courses))
    told = set(state["grades_told"])
    since = (now - dt.timedelta(days=4)).astimezone(dt.timezone.utc).isoformat()
    graded, commit = {}, []
    for aid, cid, name, score, pts, gat in c.execute(
            f"""select a.id, a.course_id, a.name, s.score, a.points_possible, s.graded_at
                from assignments a join submissions s on s.assignment_id=a.id
                where a.course_id in ({q}) and s.score is not null and s.graded_at > ?""",
            (*courses, since)):
        if str(aid) in told:
            continue
        graded.setdefault(courses[cid], []).append(
            {"name": _short(name), "score": score, "out_of": pts})
        commit.append(("grades_told", str(aid)))
    # first run: only the last day's grades count as new (older ones are a backlog, marked told)
    if not state.get("school_seeded"):
        commit.append(("school_seeded", True))
        cut = (now - dt.timedelta(days=1)).astimezone(dt.timezone.utc).isoformat()
        recent = {r[0] for r in c.execute("select assignment_id from submissions where graded_at > ?", (cut,))}
        names_recent = {r[0] for r in c.execute(
            "select a.name from assignments a join submissions s on s.assignment_id=a.id where s.graded_at > ?", (cut,))}
        graded = {k: [x for x in v if any(_short(n) == x["name"] for n in names_recent)] for k, v in graded.items()}
        graded = {k: v for k, v in graded.items() if v}
    due, missing = [], []
    horizon = now + dt.timedelta(days=7 if now.weekday() == 0 else 2)
    for aid, cid, name, due_at, pts, wf, sub, miss in c.execute(
            f"""select a.id, a.course_id, a.name, a.due_at, a.points_possible, s.workflow_state,
                       s.submitted_at, s.missing
                from assignments a left join submissions s on s.assignment_id=a.id
                where a.course_id in ({q}) and a.due_at is not null""", tuple(courses)):
        d = _pt(due_at)
        if d is None:
            continue
        done = (wf in ("submitted", "graded", "pending_review")) or sub is not None
        if miss and not done and d > now - dt.timedelta(days=14):
            missing.append({"course": courses[cid], "name": _short(name)})
        elif not done and now < d <= horizon:
            due.append({"course": courses[cid], "name": _short(name), "due": _when(d, now),
                        "due_sort": d.isoformat(), "points": pts})
    due.sort(key=lambda x: x["due_sort"])
    grade_moves = []
    for cid, score in c.execute(f"select course_id, current_score from enrollments where course_id in ({q})",
                                tuple(courses)):
        if score is None:
            continue
        prev = state["course_scores"].get(str(cid))
        if prev is not None and abs(score - prev) >= 2:
            grade_moves.append({"course": courses[cid], "from": round(prev, 1), "to": round(score, 1)})
        if prev is None or abs(score - prev) >= 2:
            commit.append(("course_score", (str(cid), score)))
    c.close()
    facts = {}
    if graded:
        facts["newly_graded"] = [{"course": k, "items": v} for k, v in graded.items()]
    if due:
        groups: dict = {}
        for x in due:
            g = groups.setdefault((x["course"], x["due"]), {"course": x["course"], "due": x["due"], "items": []})
            g["items"].append(x["name"] + (f" ({x['points']:.0f} pts)" if (x["points"] or 0) >= 50 else ""))
        facts["due_soon"] = [dict(g, count=len(g["items"])) for g in groups.values()]
        facts["due_window"] = "this week" if now.weekday() == 0 else "the next two days"
    if missing:
        facts["missing"] = missing
    if grade_moves:
        facts["course_grade_changes"] = grade_moves
    return (facts or None), commit


def _course_name(name: str, code: str) -> str:
    m = re.match(r"\s*([A-Z]+\s*C?\d+[A-Z]?)\s*:\s*([^-]+)", name or "")
    return f"{m.group(1)} ({m.group(2).strip()})" if m else (code or name or "").strip()


def _short(name: str) -> str:
    return re.sub(r"\s+", " ", re.sub(r"^Assignment\s+\d+\s*[:,]\s*", "", name or "")).strip()[:90]


# ── calendar (Nextcloud + Google) ─────────────────────────────────────────
def nextcloud_events(now: dt.datetime) -> list[dict]:
    pw = NC_PW_FILE.read_text().strip()
    a = (now - dt.timedelta(days=14)).astimezone(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    b = (now + dt.timedelta(days=9)).astimezone(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    body = f"""<?xml version="1.0"?><c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
<d:prop><c:calendar-data><c:expand start="{a}" end="{b}"/></c:calendar-data></d:prop>
<c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT"><c:time-range start="{a}" end="{b}"/>
</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"""
    import base64
    req = urllib.request.Request(NC_URL, data=body.encode(), method="REPORT", headers={
        "Depth": "1", "Content-Type": "application/xml",
        "Authorization": "Basic " + base64.b64encode(f"brandon:{pw}".encode()).decode()})
    xml = urllib.request.urlopen(req, timeout=10, context=_ssl_noverify).read().decode("utf-8", "replace")
    xml = xml.replace("&#13;", "").replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")
    out = []
    for ev in re.findall(r"BEGIN:VEVENT(.*?)END:VEVENT", xml, re.S):
        ev = re.sub(r"\n[ \t]", "", ev)   # unfold
        f = {}
        for line in ev.splitlines():
            m = re.match(r"([A-Z-]+)((?:;[^:]*)?):(.*)", line)
            if m and m.group(1) not in f:
                f[m.group(1)] = (m.group(2), m.group(3).strip())
        if "DTSTART" not in f or f.get("STATUS", ("", ""))[1] == "CANCELLED":
            continue
        start, all_day = _ics_time(*f["DTSTART"])
        end, _ = _ics_time(*f.get("DTEND", f["DTSTART"]))
        title = f.get("SUMMARY", ("", ""))[1].replace("\\,", ",")
        out.append({"title": title, "start": start, "end": end, "all_day": all_day,
                    "location": f.get("LOCATION", ("", ""))[1].replace("\\,", ",").replace("\\n", " ")[:80],
                    "kind": _guess_kind(title), "source": "nextcloud",
                    "id": f.get("UID", ("", title))[1] + start})
    return out


def _ics_time(params: str, v: str) -> tuple[str, bool]:
    if "VALUE=DATE" in params or len(v) == 8:
        return f"{v[:4]}-{v[4:6]}-{v[6:8]}", True
    t = dt.datetime.strptime(v[:15], "%Y%m%dT%H%M%S")
    if v.endswith("Z"):
        t = t.replace(tzinfo=dt.timezone.utc)
    else:
        m = re.search(r"TZID=([^;:]+)", params)
        t = t.replace(tzinfo=ZoneInfo(m.group(1)) if m else PT)
    return t.astimezone(PT).isoformat(), False


def _guess_kind(title: str) -> str:
    t = title.lower()
    if re.search(r"birthday|anniversary", t):
        return "important_date"
    if re.search(r"trip|flight|vacation|hotel|travel", t):
        return "trip"
    if re.search(r"meeting|zoom|call|interview", t):
        return "meeting"
    if re.search(r"appointment|appt|doctor|dentist|service|dmv", t):
        return "appointment"
    return "plan"


def calendar(state: dict, now: dt.datetime, google: dict | None) -> tuple[dict | None, list, list]:
    events, errors = [], []
    try:
        events += nextcloud_events(now)
    except Exception as e:
        errors.append(f"Nextcloud calendar unreadable ({type(e).__name__})")
    if google is not None:
        for e in google.get("events") or []:
            e = dict(e); e["source"] = "google"; events.append(e)
    # merge duplicates (same title + same start day)
    seen, merged = set(), []
    for e in events:
        k = (re.sub(r"\W", "", (e.get("title") or "").lower())[:30], (e.get("start") or "")[:10])
        if k in seen:
            continue
        seen.add(k); merged.append(e)
    told = set(state["reminders_told"])
    today, upcoming, welcome, commit = [], [], [], []
    monday = now.weekday() == 0
    for e in merged:
        s, en = _pt(e.get("start")), _pt(e.get("end"))
        if s is None:
            continue
        if en is None:
            en = s
        all_day = bool(e.get("all_day"))
        if all_day and en.date() > s.date():
            last_day = en.date() - dt.timedelta(days=1)   # all-day DTEND is exclusive
        else:
            last_day = en.date()
        days = (s.date() - now.date()).days
        kind = e.get("kind") or "plan"
        item = {"title": e.get("title"), "when": _when(s, now, all_day), "kind": kind,
                "location": e.get("location") or "", "online": bool(e.get("online")),
                "note": e.get("note") or ""}
        eid = e.get("id") or e.get("title")
        # trips: welcome back once, in the first 3 days after the last day
        if kind == "trip" and 0 < (now.date() - last_day).days <= 3:
            k = _key("trip", eid)
            if k not in set(state["trips_told"]):
                welcome.append({"trip": e.get("title"), "where": e.get("location") or ""})
                commit.append(("trips_told", k))
            continue
        if s.date() <= now.date() <= last_day and days <= 0:
            if all_day and kind == "important_date" or not all_day and s > now or all_day:
                k = _key("today", eid, now.date())
                today.append(item); commit.append(("reminders_told", k))
            continue
        if days <= 0:
            continue
        # reminder moments: day before; Monday look-ahead for the week; important dates also ~a week ahead
        moment = None
        if days == 1:
            moment = "tomorrow"
        elif monday and days <= 6:
            moment = "this_week"
        elif kind == "important_date" and 5 <= days <= 8:
            moment = "next_week"
        if moment:
            k = _key(moment, eid)
            if k not in told:
                upcoming.append({**item, "reminder": moment})
                commit.append(("reminders_told", k))
    facts = {}
    if today:
        facts["today"] = today
    if upcoming:
        facts["coming_up"] = upcoming
    if welcome:
        facts["welcome_back_from_trip"] = welcome
    return (facts or None), commit, errors


# ── email (from the Gmail/Proton reader, brief-google.json) ───────────────
def email_facts(state: dict, google: dict | None) -> tuple[list | None, list]:
    if not google:
        return None, []
    told = set(state["emails_told"])
    out, commit = [], []
    for m in google.get("email") or []:
        k = _key(m.get("from"), m.get("subject"))
        if k in told:
            continue
        out.append({k2: m.get(k2) for k2 in ("from", "subject", "why", "urgent")})
        commit.append(("emails_told", k))
    return (out or None), commit


# ── weather: only when it is not a normal day ─────────────────────────────
def weather(latlon=HOME_LATLON) -> dict | None:
    lat, lon = latlon
    u = (f"https://api.open-meteo.com/v1/forecast?latitude={lat}&longitude={lon}"
         "&daily=temperature_2m_max,temperature_2m_min,precipitation_sum,precipitation_probability_max,"
         "wind_gusts_10m_max,weather_code&temperature_unit=fahrenheit&wind_speed_unit=mph&precipitation_unit=inch"
         "&timezone=America/Los_Angeles&forecast_days=1")
    d = json.loads(urllib.request.urlopen(u, timeout=8).read())["daily"]
    hi, lo = d["temperature_2m_max"][0], d["temperature_2m_min"][0]
    rain_p, rain = d["precipitation_probability_max"][0] or 0, d["precipitation_sum"][0] or 0
    gust, code = d["wind_gusts_10m_max"][0] or 0, d["weather_code"][0]
    why = []
    if rain_p >= 50 or rain >= 0.1:
        why.append(f"rain likely ({rain_p}% chance, about {rain:.2f} inch)")
    if code in (95, 96, 99):
        why.append("thunderstorms")
    if hi >= 92:
        why.append(f"hot, high of {hi:.0f}")
    if lo <= 40:
        why.append(f"cold, down to {lo:.0f}")
    if gust >= 35:
        why.append(f"strong wind, gusts to {gust:.0f} mph")
    try:
        a = json.loads(urllib.request.urlopen(
            f"https://air-quality-api.open-meteo.com/v1/air-quality?latitude={lat}&longitude={lon}"
            "&hourly=us_aqi&timezone=America/Los_Angeles&forecast_days=1", timeout=8).read())
        aqi = max(x for x in a["hourly"]["us_aqi"] if x is not None)
        if aqi >= 120:
            why.append(f"unhealthy air (AQI up to {aqi:.0f})")
    except Exception:
        pass
    if not why:
        return None
    return {"unusual": why, "high": round(hi), "low": round(lo)}


# ── put it together ───────────────────────────────────────────────────────
def gather(homelab: dict | None = None, latlon=HOME_LATLON, now: dt.datetime | None = None) -> tuple[dict, list]:
    """Returns (facts, commit). Apply commit with commit_state(commit) only after it was spoken."""
    now = now or dt.datetime.now(PT)
    state = load_state()
    facts: dict = {"now": now.strftime("%A %B %-d, %-I:%M %p")}
    commit: list = []
    errors: list = []
    google = None
    try:
        google = json.loads(GOOGLE_FILE.read_text())
        age_h = (time.time() - google.get("generated_at", 0)) / 3600
        if age_h > 8:
            errors.append(f"Gmail/Google Calendar data is {age_h:.0f} hours old")
            google = None
    except Exception:
        errors.append("Gmail/Google Calendar data missing")
    for name, fn in (("school", lambda: school(state, now)),
                     ("email", lambda: email_facts(state, google))):
        try:
            f, c = fn()
            if f:
                facts[name] = f
            commit += c
        except Exception as e:
            errors.append(f"{name} unreadable ({type(e).__name__}: {e})"[:160])
    try:
        f, c, errs = calendar(state, now, google)
        if f:
            facts["calendar"] = f
        commit += c; errors += errs
    except Exception as e:
        errors.append(f"calendar unreadable ({type(e).__name__})")
    try:
        w = weather(latlon)
        if w:
            facts["weather"] = w
    except Exception:
        pass   # normal weather is never mentioned anyway
    if homelab:
        facts.update({k: v for k, v in homelab.items() if v})
    if errors:
        facts["brief_problems"] = errors
    return facts, commit


def commit_state(commit: list) -> None:
    s = load_state()
    for k, v in commit:
        if k == "course_score":
            s["course_scores"][v[0]] = v[1]
        elif k == "school_seeded":
            s["school_seeded"] = True
        elif k == "last_morning":
            s["last_morning"] = v
        elif v not in s[k]:
            s[k].append(v)
    s["last_brief"] = time.time()
    save_state(s)


if __name__ == "__main__":
    # On demand (voice Claude: "give me my brief"): prints the facts, marks nothing as told.
    import sys
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import homelab
    lab, lab_err = homelab.gather()
    f, c = gather(lab)
    if lab_err:
        f.setdefault("brief_problems", []).extend(lab_err)
    print(json.dumps(f, indent=1, ensure_ascii=False))
    print(f"\n{len(c)} state changes pending", file=sys.stderr)

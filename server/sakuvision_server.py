#!/usr/bin/env python3
"""SakuVision server: iPhone/glasses app <-> persistent headless Claude Code.

Protocol: docs/PROTOCOL.md. One WebSocket client at a time is expected (the phone),
but several are tolerated (e.g. a test client); answers go to the client that asked.

Claude runs as ONE long-lived `claude -p --input-format stream-json` process, so the
prompt cache stays warm and the conversation keeps its context. It is restarted with
--resume if it dies, and rotated to a fresh session nightly (when idle).
"""
from __future__ import annotations

import asyncio
import base64
import datetime as dt
import hmac
import ipaddress
import json
import logging
import os
import re
import secrets
import signal
import time
import uuid
from pathlib import Path

from aiohttp import ClientSession, ClientTimeout, WSMsgType, web

# ── config ─────────────────────────────────────────────────────────────────
HERE = Path(__file__).resolve().parent
STATE = Path(os.environ.get("SAKUVISION_STATE", Path.home() / ".sakuvision"))
PORT = int(os.environ.get("SAKUVISION_PORT", "18790"))
MODEL = os.environ.get("SAKUVISION_MODEL", "claude-sonnet-5-5")
CLAUDE_BIN = os.environ.get("SAKUVISION_CLAUDE", "claude")
CLAUDE_CWD = os.environ.get("SAKUVISION_CWD", str(Path.home()))
FRAME_MAX_AGE = 15.0          # seconds a frame stays attachable
ROTATE_HOUR = 4               # local hour for nightly fresh session
ROTATE_TOKENS = 600_000       # rotate early if the context gets this big
ALLOWED_NETS = [ipaddress.ip_network(n) for n in
                ("127.0.0.0/8", "::1/128", "100.64.0.0/10", "fd7a:115c:a1e0::/48")]
WEBHOOKS = Path.home() / ".config/saku-discord/webhooks.json"

log = logging.getLogger("sakuvision")


def load_token() -> str:
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    f = STATE / "token"
    if f.exists() and len(f.read_text().strip()) >= 32:
        return f.read_text().strip()
    tok = secrets.token_hex(32)
    f.write_text(tok + "\n")
    f.chmod(0o600)
    return tok


TOKEN = load_token()


# ── speech text shaping ────────────────────────────────────────────────────
_EMOJI = re.compile("[\U0001F000-\U0001FAFF☀-➿️‍]")
_URL = re.compile(r"https?://\S+")
_CODE = re.compile(r"`{1,3}([^`]*)`{1,3}")
_MD = re.compile(r"(\*\*|__|\*|_|#{1,6}\s|^>\s?)", re.M)
_BULLET = re.compile(r"^\s*(?:[-•]|\d+[.)])\s+", re.M)


def speakable(text: str) -> str:
    t = _URL.sub("a link", text)
    t = _CODE.sub(r"\1", t)
    t = _BULLET.sub("", t)
    t = _MD.sub("", t)
    t = _EMOJI.sub("", t)
    t = t.replace("→", " to ").replace("~", "about ").replace("&", " and ")
    return re.sub(r"\s+", " ", t).strip()


class Splitter:
    """Turns a stream of text deltas into speakable sentences as early as possible."""
    END = re.compile(r"(?<=[.!?])[\"')\]]?\s+|\n+")

    def __init__(self) -> None:
        self.buf = ""
        self.first = True

    def feed(self, delta: str) -> list[str]:
        self.buf += delta
        out: list[str] = []
        while True:
            m = self.END.search(self.buf)
            if m and len(self.buf[:m.end()].strip()) >= 2:
                cut = m.end()
            elif self.first and len(self.buf) > 70 and (i := self.buf.rfind(", ")) > 25:
                cut = i + 2      # speak the first clause early
            elif len(self.buf) > 220 and (i := self.buf.rfind(" ")) > 120:
                cut = i + 1
            else:
                break
            s = speakable(self.buf[:cut])
            self.buf = self.buf[cut:]
            if s:
                out.append(s)
                self.first = False
        return out

    def flush(self) -> list[str]:
        s = speakable(self.buf)
        self.buf = ""
        return [s] if s else []


# ── alerts (Discord #logs, only things that need Brandon) ─────────────────
_last_alert: dict[str, float] = {}


async def alert(key: str, text: str, every: float = 6 * 3600) -> None:
    now = time.time()
    if now - _last_alert.get(key, 0) < every:
        return
    _last_alert[key] = now
    log.warning("ALERT %s: %s", key, text)
    try:
        url = json.loads(WEBHOOKS.read_text())["logs"]
        async with ClientSession(timeout=ClientTimeout(total=10)) as s:
            await s.post(url, json={"username": "SakuVision", "content": text[:1900]})
    except Exception as e:  # never let alerting break the server
        log.error("alert send failed: %s", e)


# ── Claude worker ──────────────────────────────────────────────────────────
class Turn:
    def __init__(self, tid: str, sink) -> None:
        self.id = tid
        self.sink = sink              # async callable(dict)
        self.split = Splitter()
        self.seq = 0
        self.t0 = time.monotonic()
        self.first_ms: int | None = None
        self.full = ""
        self.done = asyncio.Event()
        self.cancelled = False

    async def say(self, sentences: list[str]) -> None:
        for s in sentences:
            if self.cancelled:
                return
            if self.first_ms is None:
                self.first_ms = int((time.monotonic() - self.t0) * 1000)
            await self.sink({"t": "say", "id": self.id, "seq": self.seq, "text": s})
            self.seq += 1         # seq starts at 0 (the app speaks 0, 1, 2 ... in order)


class Worker:
    def __init__(self) -> None:
        self.proc: asyncio.subprocess.Process | None = None
        self.session_id: str | None = None
        self.turn: Turn | None = None
        self.lock = asyncio.Lock()
        self.start_lock = asyncio.Lock()
        self.reader: asyncio.Task | None = None
        self.started_day: str | None = None
        self.context_tokens = 0
        self.crashes: list[float] = []
        self.limit_until: str | None = None

    # session bookkeeping persists across server restarts
    def _load_session(self) -> str | None:
        f = STATE / "session.json"
        try:
            d = json.loads(f.read_text())
            self.started_day = d.get("day")
            return d.get("id")
        except Exception:
            return None

    def _save_session(self) -> None:
        (STATE / "session.json").write_text(json.dumps(
            {"id": self.session_id, "day": self.started_day}))

    @staticmethod
    def _transcript_exists(sid: str) -> bool:
        # Claude Code writes the transcript only after the first message; resuming a
        # session that never got one fails with "No conversation found".
        proj = Path.home() / ".claude" / "projects" / re.sub(r"[^A-Za-z0-9]", "-", CLAUDE_CWD)
        return (proj / f"{sid}.jsonl").exists()

    async def start(self, fresh: bool = False) -> None:
        async with self.start_lock:          # never two workers at once
            if self.alive():
                return
            await self._start(fresh)

    async def _start(self, fresh: bool) -> None:
        resume = None if fresh else self._load_session()
        if resume and not self._transcript_exists(resume):
            resume = None
        args = [CLAUDE_BIN, "-p", "--input-format", "stream-json",
                "--output-format", "stream-json", "--verbose",
                "--include-partial-messages", "--model", MODEL,
                "--permission-mode", "auto",
                "--settings", str(HERE / "voice-settings.json"),
                "--append-system-prompt", (HERE / "voice-prompt.md").read_text()]
        if resume:
            args += ["--resume", resume]
            self.session_id = resume
        else:
            self.session_id = str(uuid.uuid4())
            self.started_day = dt.date.today().isoformat()
            self.context_tokens = 0
            args += ["--session-id", self.session_id]
        self._save_session()
        env = {k: v for k, v in os.environ.items()
               if k not in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")}  # bill the Max plan
        env["SAKUVISION"] = "1"
        errlog = open(STATE / "claude-stderr.log", "ab")
        self.proc = await asyncio.create_subprocess_exec(
            *args, cwd=CLAUDE_CWD, env=env, stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE, stderr=errlog, limit=64 * 1024 * 1024,
            start_new_session=True)
        self.reader = asyncio.create_task(self._read(self.proc))
        log.info("claude started pid=%s session=%s resume=%s", self.proc.pid,
                 self.session_id, bool(resume))

    async def stop(self) -> None:
        p = self.proc
        self.proc = None
        if p and p.returncode is None:
            try:
                p.stdin.close()
                await asyncio.wait_for(p.wait(), 5)
            except Exception:
                try:
                    os.killpg(p.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass

    def alive(self) -> bool:
        return self.proc is not None and self.proc.returncode is None

    async def _send(self, obj: dict) -> None:
        if not self.alive():
            raise RuntimeError("claude not running")
        self.proc.stdin.write((json.dumps(obj) + "\n").encode())
        await self.proc.stdin.drain()

    async def _read(self, proc) -> None:
        try:
            while True:
                line = await proc.stdout.readline()
                if not line:
                    break
                try:
                    j = json.loads(line)
                except ValueError:
                    continue
                await self._event(j)
        except Exception as e:
            log.exception("reader crashed: %s", e)
        rc = await proc.wait()
        if proc is self.proc or self.proc is None:
            log.error("claude exited rc=%s", rc)
            t = self.turn
            if t and not t.done.is_set():
                await t.sink({"t": "error", "id": t.id,
                              "text": "My brain process restarted. Ask me again."})
                t.done.set()
            if proc is self.proc:
                self.proc = None
                asyncio.create_task(self._restart())

    async def _restart(self) -> None:
        now = time.time()
        self.crashes = [c for c in self.crashes if now - c < 600] + [now]
        if len(self.crashes) >= 5:
            await alert("crashloop", "SakuVision: the Claude worker keeps exiting (5x in 10 min, "
                        "even with fresh sessions). Glasses answers are failing. "
                        "Log: ~/.sakuvision/claude-stderr.log")
        await asyncio.sleep(min(2 * len(self.crashes), 30))
        # 2nd crash in a row: the resumed session itself may be the cause -> fresh
        await self.start(fresh=len(self.crashes) >= 2)

    async def _event(self, j: dict) -> None:
        t = self.turn
        typ = j.get("type")
        if typ == "stream_event" and t:
            ev = j.get("event", {})
            et = ev.get("type")
            if et == "content_block_delta" and ev.get("delta", {}).get("type") == "text_delta":
                d = ev["delta"]["text"]
                t.full += d
                if not t.cancelled:
                    await t.sink({"t": "delta", "id": t.id, "text": d})
                    await t.say(t.split.feed(d))
            elif et == "content_block_start" and ev.get("content_block", {}).get("type") == "tool_use":
                name = ev["content_block"].get("name", "tool")
                # a sentence boundary before tools so the acknowledgement is spoken now
                await t.say(t.split.flush())
                if not t.full.endswith(" "):
                    t.full += " "
                await t.sink({"t": "working", "id": t.id, "what": name})
        elif typ == "result":
            usage = j.get("usage") or {}
            self.context_tokens = (usage.get("input_tokens", 0) + usage.get("cache_read_input_tokens", 0)
                                   + usage.get("cache_creation_input_tokens", 0))
            res = j.get("result") or ""
            if j.get("is_error") and t and not t.cancelled:
                m = re.search(r"hit your .*?limit.*", res, re.I)
                msg = (f"I hit the Claude usage limit. {speakable(m.group(0))}" if m
                       else "Something went wrong on my side. Try again.")
                if m:
                    self.limit_until = m.group(0)
                    await alert("limit", f"SakuVision: Claude usage limit hit ({m.group(0)})", 3 * 3600)
                await t.sink({"t": "error", "id": t.id, "text": msg})
            elif t and not t.cancelled:
                self.limit_until = None
                await t.say(t.split.flush())
                await t.sink({"t": "done", "id": t.id, "text": speakable(t.full),
                              "firstMs": t.first_ms,
                              "ms": int((time.monotonic() - t.t0) * 1000)})
            if t:
                t.done.set()

    async def ask(self, tid: str, text: str, jpeg: bytes | None, sink) -> None:
        # one answer at a time; a new ask cancels the running one
        if self.turn and not self.turn.done.is_set():
            await self.cancel(self.turn.id)
        async with self.lock:
            if not self.alive():
                await self.start()
            content: list[dict] = []
            if jpeg:
                content.append({"type": "image", "source": {
                    "type": "base64", "media_type": "image/jpeg",
                    "data": base64.b64encode(jpeg).decode()}})
            content.append({"type": "text", "text": text or "(no words, just look)"})
            self.turn = Turn(tid, sink)
            await self._send({"type": "user", "message": {"role": "user", "content": content},
                              "parent_tool_use_id": None})
            log.info("ask %s img=%s: %s", tid, bool(jpeg), text[:120])

    async def cancel(self, tid: str) -> None:
        t = self.turn
        if not t or t.id != tid or t.done.is_set():
            return
        t.cancelled = True
        try:
            await self._send({"type": "control_request", "request_id": uuid.uuid4().hex[:8],
                              "request": {"subtype": "interrupt"}})
            await asyncio.wait_for(t.done.wait(), 5)
        except Exception as e:
            log.warning("interrupt failed (%s); restarting worker", e)
            await self.stop()
            t.done.set()
        log.info("cancelled %s", tid)

    async def maybe_rotate(self) -> None:
        """Fresh session nightly or when the context is huge — only while idle."""
        if self.turn and not self.turn.done.is_set():
            return
        now = dt.datetime.now()
        due_day = self.started_day and self.started_day != now.date().isoformat() and now.hour >= ROTATE_HOUR
        if due_day or self.context_tokens > ROTATE_TOKENS:
            log.info("rotating session (day=%s tokens=%s)", self.started_day, self.context_tokens)
            await self.stop()
            await self.start(fresh=True)


# ── web app ────────────────────────────────────────────────────────────────
class Hub:
    def __init__(self) -> None:
        self.worker = Worker()
        self.frame: tuple[float, bytes] | None = None
        self.clients: set[web.WebSocketResponse] = set()
        self.last_seen = 0.0
        self.device: dict = {}
        self.glasses: dict = {}
        self.stats: list[dict] = []


hub = Hub()


def allowed(request: web.Request) -> bool:
    try:
        ip = ipaddress.ip_address(request.remote or "")
    except ValueError:
        return False
    if not any(ip in n for n in ALLOWED_NETS):
        return False
    auth = request.headers.get("Authorization", "")
    tok = auth[7:] if auth.startswith("Bearer ") else request.query.get("token", "")
    return hmac.compare_digest(tok.encode(), TOKEN.encode())


async def health(_request: web.Request) -> web.Response:
    pexp = hub.device.get("profileExpires")
    days = None
    if pexp:
        try:
            days = round((dt.datetime.fromisoformat(pexp.replace("Z", "+00:00"))
                          - dt.datetime.now(dt.timezone.utc)).total_seconds() / 86400, 1)
        except ValueError:
            pass
    return web.json_response({
        "ok": hub.worker.alive(), "model": MODEL, "clients": len(hub.clients),
        "lastSeenAgoS": int(time.time() - hub.last_seen) if hub.last_seen else None,
        "appVersion": hub.device.get("app"), "profileDaysLeft": days,
        "glasses": hub.glasses, "limit": hub.worker.limit_until,
        "recent": hub.stats[-10:],
    })


async def ws_handler(request: web.Request) -> web.StreamResponse:
    if not allowed(request):
        log.warning("rejected %s", request.remote)
        return web.json_response({"error": "unauthorized"}, status=401)
    ws = web.WebSocketResponse(heartbeat=30, max_msg_size=16 * 1024 * 1024)
    await ws.prepare(request)
    hub.clients.add(ws)
    hub.last_seen = time.time()
    log.info("client connected %s (%d)", request.remote, len(hub.clients))

    async def sink(msg: dict) -> None:
        if not ws.closed:
            await ws.send_json(msg)
        if msg["t"] in ("done", "error"):
            hub.stats.append({k: msg.get(k) for k in ("t", "firstMs", "ms")} | {"at": int(time.time())})
            hub.stats[:] = hub.stats[-50:]

    if not hub.worker.alive():
        await hub.worker.start()
    await ws.send_json({"t": "ready", "session": hub.worker.session_id, "model": MODEL})
    try:
        async for m in ws:
            if m.type != WSMsgType.TEXT:
                continue
            hub.last_seen = time.time()
            try:
                j = json.loads(m.data)
            except ValueError:
                continue
            t = j.get("t")
            if t == "frame" and j.get("jpeg"):
                try:
                    hub.frame = (time.time(), base64.b64decode(j["jpeg"]))
                except ValueError:
                    pass
            elif t == "ask":
                tid = j.get("id") or uuid.uuid4().hex
                jpeg = None
                if j.get("useFrame") and hub.frame and time.time() - hub.frame[0] < FRAME_MAX_AGE:
                    jpeg = hub.frame[1]
                    hub.frame = None      # used once; never leak into a later question
                try:
                    await hub.worker.ask(tid, (j.get("text") or "").strip(), jpeg, sink)
                except Exception as e:
                    log.exception("ask failed")
                    await sink({"t": "error", "id": tid, "text": "I couldn't reach my brain process. Try again."})
            elif t == "cancel":
                await hub.worker.cancel(j.get("id", ""))
            elif t == "hello":
                hub.device = {k: j.get(k) for k in ("app", "build", "device", "profileExpires")}
                log.info("hello %s", hub.device)
            elif t == "log":
                log.info("app[%s]: %s", j.get("phase", "?"), str(j.get("msg", ""))[:300])
            elif t == "state":
                hub.glasses = j.get("glasses") or {}
            elif t == "ping":
                await ws.send_json({"t": "pong"})
    finally:
        hub.clients.discard(ws)
        log.info("client gone (%d)", len(hub.clients))
    return ws


async def housekeeping(_app: web.Application) -> None:
    while True:
        await asyncio.sleep(60)
        try:
            await hub.worker.maybe_rotate()
            h = json.loads((await health(None)).text)
            d = h["profileDaysLeft"]
            if d is not None and d < 2:
                await alert("profile", f"SakuVision: the iPhone app's signature expires in {d} days "
                            "and has not been renewed. Unlock your phone on Wi-Fi for a minute; if this "
                            "keeps showing, check atvloadly (it may need a new Apple 2FA login).",
                            12 * 3600)
            g = hub.glasses
            if g.get("connected") and g.get("registered") is False:
                await alert("unregistered", "SakuVision: glasses are connected but the app is no longer "
                            "registered with Meta AI. Most likely a glasses firmware update switched "
                            "Developer Mode off: Meta AI app > Settings > App info > tap version 5x > "
                            "Developer Mode on, then open SakuVision.", 12 * 3600)
        except Exception:
            log.exception("housekeeping")


async def on_start(app: web.Application) -> None:
    await hub.worker.start()
    app["hk"] = asyncio.create_task(housekeeping(app))


async def on_stop(app: web.Application) -> None:
    app["hk"].cancel()
    await hub.worker.stop()


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    app = web.Application(client_max_size=16 * 1024 * 1024)
    app.router.add_get("/health", health)
    app.router.add_get("/ws", ws_handler)
    app.on_startup.append(on_start)
    app.on_cleanup.append(on_stop)
    web.run_app(app, host="0.0.0.0", port=PORT, access_log=None, print=None)


if __name__ == "__main__":
    main()

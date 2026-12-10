"""SakuVoice gateway (runs on saku-server, D:\\SakuVoice\\gateway).

One HTTP service in front of several TTS engines. Each engine runs as its own worker
process (own venv). Only ONE engine runs at a time: starting an engine kills every other
worker first, so an unselected engine never holds GPU memory or RAM.

  GET  /health                 -> {"ok":true,"active":"kokoro"|null,...}
  GET  /voices                 -> {"engines":[{id,name,device,voices:[{id,name}],state}],"active":..}
  POST /select  {"engine"}     -> start that engine now (stop the others)
  POST /synth   {"engine","voice","text","speed"} -> audio/wav (starts/switches engine if needed)
  POST /unload                 -> stop every worker (frees the GPU completely)

Only localhost and docker-host may call it.
"""
import io, json, os, socket, subprocess, sys, threading, time, urllib.request, wave

try:
    import lameenc
except ImportError:  # MP3 is optional; WAV is always available
    lameenc = None
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = os.path.dirname(os.path.abspath(__file__))
PORT = 18791
ALLOWED = {"127.0.0.1", "192.168.10.114"}
LOG = os.path.join(BASE, "gateway.log")
PIDFILE = os.path.join(BASE, "worker.pid")
ENGINES = json.load(open(os.path.join(BASE, "engines.json"), encoding="utf-8"))

lock = threading.Lock()          # one engine switch at a time
active = {"id": None, "proc": None, "port": None, "since": 0.0}


def log(msg):
    line = time.strftime("%Y-%m-%d %H:%M:%S ") + msg
    print(line, flush=True)
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
        if os.path.getsize(LOG) > 5_000_000:
            os.replace(LOG, LOG + ".1")
    except OSError:
        pass


def wav_to_mp3(wav, kbps=64):
    with wave.open(io.BytesIO(wav)) as w:
        sr, ch, pcm = w.getframerate(), w.getnchannels(), w.readframes(w.getnframes())
    enc = lameenc.Encoder()
    enc.set_bit_rate(kbps); enc.set_in_sample_rate(sr); enc.set_channels(ch); enc.set_quality(2)
    return enc.encode(pcm) + enc.flush()


def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


def kill_tree(proc):
    if proc and proc.poll() is None:
        subprocess.run(["taskkill", "/PID", str(proc.pid), "/T", "/F"], capture_output=True)
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            pass


def stop_all(reason):
    if active["proc"]:
        log(f"stopping {active['id']} ({reason})")
        kill_tree(active["proc"])
    active.update(id=None, proc=None, port=None, since=0.0)
    try:
        os.remove(PIDFILE)
    except OSError:
        pass


def kill_stale_worker():
    # A worker left over from a previous gateway run (gateway killed/restarted) would keep
    # holding GPU memory: kill it on startup.
    try:
        pid = int(open(PIDFILE).read().strip())
    except (OSError, ValueError):
        return
    r = subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], capture_output=True, text=True)
    log(f"stale worker {pid}: {r.stdout.strip() or r.stderr.strip()}")
    try:
        os.remove(PIDFILE)
    except OSError:
        pass


def worker_up(port, timeout=2.0):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=timeout) as r:
            return json.load(r).get("ok", False)
    except Exception:
        return False


def ensure(engine_id):
    """Make engine_id the only running engine. Returns its port."""
    with lock:
        if active["id"] == engine_id and active["proc"] and active["proc"].poll() is None:
            return active["port"]
        eng = ENGINES[engine_id]
        stop_all(f"switching to {engine_id}")
        port = free_port()
        env = dict(os.environ, HF_HOME=r"D:\SakuVoice\hf", PYTHONUNBUFFERED="1", PYTHONIOENCODING="utf-8")
        env.update(eng.get("env", {}))
        out = open(os.path.join(BASE, f"worker-{engine_id}.log"), "a", encoding="utf-8")
        t0 = time.time()
        proc = subprocess.Popen([eng["python"], eng["worker"], str(port)], cwd=BASE, env=env,
                                stdout=out, stderr=subprocess.STDOUT,
                                creationflags=subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.ABOVE_NORMAL_PRIORITY_CLASS)
        deadline = t0 + eng.get("start_timeout", 240)
        while time.time() < deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"{engine_id} worker exited with {proc.returncode} (see worker-{engine_id}.log)")
            if worker_up(port):
                active.update(id=engine_id, proc=proc, port=port, since=time.time())
                open(PIDFILE, "w").write(str(proc.pid))
                log(f"started {engine_id} on :{port} in {time.time() - t0:.1f}s")
                return port
            time.sleep(0.25)
        kill_tree(proc)
        raise RuntimeError(f"{engine_id} did not start within {eng.get('start_timeout', 240)}s")


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _send(self, code, body, ctype="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _guard(self):
        if self.client_address[0] not in ALLOWED:
            self._send(403, {"error": "forbidden"})
            return False
        return True

    def _json(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def do_GET(self):
        if not self._guard():
            return
        if self.path == "/health":
            running = active["proc"] is not None and active["proc"].poll() is None
            self._send(200, {"ok": True, "active": active["id"] if running else None,
                             "since": active["since"]})
        elif self.path == "/voices":
            engines = [{"id": k, "name": v["name"], "device": v["device"], "voices": v["voices"],
                        "state": "running" if active["id"] == k else "stopped"} for k, v in ENGINES.items()
                       if v.get("enabled", True)]
            self._send(200, {"engines": engines, "active": active["id"]})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._guard():
            return
        try:
            req = self._json()
            if self.path == "/select":
                ensure(req["engine"])
                self._send(200, {"ok": True, "active": active["id"]})
            elif self.path == "/warm":
                # wake the GPU out of its idle clocks before real sentences arrive (result discarded)
                eng = req.get("engine")
                if eng in ENGINES and active["id"] == eng:
                    port = active["port"]
                    data = json.dumps({"text": "Okay.", "voice": ENGINES[eng]["default_voice"], "speed": 1.0}).encode()
                    t0 = time.time()
                    urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/synth", data=data,
                                           headers={"Content-Type": "application/json"}), timeout=30).read()
                    log(f"warm {eng} {time.time() - t0:.3f}s")
                self._send(200, {"ok": True})
            elif self.path == "/unload":
                with lock:
                    stop_all("unload requested")
                self._send(200, {"ok": True})
            elif self.path == "/synth":
                eng = req["engine"]
                if eng not in ENGINES:
                    return self._send(400, {"error": f"unknown engine {eng}"})
                port = ensure(eng)
                t0 = time.time()
                data = json.dumps({"text": req["text"], "voice": req.get("voice") or ENGINES[eng]["default_voice"],
                                   "speed": float(req.get("speed", 1.0))}).encode()
                r = urllib.request.Request(f"http://127.0.0.1:{port}/synth", data=data,
                                           headers={"Content-Type": "application/json"})
                with urllib.request.urlopen(r, timeout=60) as resp:
                    wav = resp.read()
                t1 = time.time()
                if req.get("format") == "mp3" and lameenc:
                    body, ctype = wav_to_mp3(wav), "audio/mpeg"
                else:
                    body, ctype = wav, "audio/wav"
                log(f"synth {eng}/{req.get('voice')} {len(req['text'])}ch -> {len(body)} B {ctype} "
                    f"in {t1 - t0:.3f}s (+{time.time() - t1:.3f}s encode)")
                self._send(200, body, ctype)
            else:
                self._send(404, {"error": "not found"})
        except Exception as e:
            log(f"error {self.path}: {e!r}")
            self._send(500, {"error": str(e)})


def watchdog():
    # If the active worker dies, forget it so the next request restarts it.
    while True:
        time.sleep(5)
        p = active["proc"]
        if p is not None and p.poll() is not None:
            log(f"worker {active['id']} died (rc={p.returncode})")
            with lock:
                active.update(id=None, proc=None, port=None, since=0.0)


if __name__ == "__main__":
    log(f"gateway starting on :{PORT}, engines={list(ENGINES)}")
    kill_stale_worker()
    threading.Thread(target=watchdog, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()

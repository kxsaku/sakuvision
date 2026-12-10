"""Tiny HTTP server shared by every engine worker (stdlib only)."""
import io, json, sys, threading, time, wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np

if sys.platform == "win32":
    # The venv launcher does not pass the priority on to the real interpreter: set it here.
    import ctypes
    ctypes.windll.kernel32.SetPriorityClass(ctypes.windll.kernel32.GetCurrentProcess(), 0x8000)  # ABOVE_NORMAL


def to_wav(audio, sr):
    a = np.asarray(audio, dtype=np.float32).reshape(-1)
    pcm = (np.clip(a, -1, 1) * 32767).astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(sr); w.writeframes(pcm)
    return buf.getvalue()


def serve(port, synth, ready_info):
    """synth(text, voice, speed) -> (float32 array, sample_rate). Calls are serialized."""
    lock = threading.Lock()

    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def _send(self, code, body, ctype):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            self._send(200, json.dumps({"ok": True, **ready_info}).encode(), "application/json")

        def do_POST(self):
            try:
                req = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
                t0 = time.time()
                with lock:
                    audio, sr = synth(req["text"], req["voice"], float(req.get("speed", 1.0)))
                wav = to_wav(audio, sr)
                print(f"synth {req['voice']} {len(req['text'])}ch {time.time() - t0:.3f}s", flush=True)
                self._send(200, wav, "audio/wav")
            except Exception as e:
                print(f"synth error: {e!r}", flush=True)
                self._send(500, json.dumps({"error": str(e)}).encode(), "application/json")

    print(f"worker ready on :{port}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()

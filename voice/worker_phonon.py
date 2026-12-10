"""Phonon 31M (Gradium) worker: CPU only (no GPU backend on Windows), q8_0, 6 threads."""
import sys, time
import numpy as np
import ptts
from worker_common import serve

port = int(sys.argv[1])
t0 = time.time()
ptts.set_num_threads(6)          # one per physical core: faster than the library default (12)
tts = ptts.TTS(lang="en", quant="q8_0")
SR = tts.sample_rate


def stretch(a, speed):
    # simple speed change by resampling (also shifts pitch slightly); Phonon has no speed control
    if abs(speed - 1.0) < 0.01:
        return a
    n = max(1, int(len(a) / speed))
    return np.interp(np.linspace(0, len(a) - 1, n), np.arange(len(a)), a).astype(np.float32)


def synth(text, voice, speed):
    return stretch(np.asarray(tts.synth(text, voice=voice or "Harper"), dtype=np.float32), speed), SR


for v in ("Harper", "Miles"):
    synth("Ready.", v, 1.0)      # warm up (first use of a voice downloads/loads it)
print(f"phonon loaded in {time.time() - t0:.1f}s", flush=True)
serve(port, synth, {"engine": "phonon", "device": "cpu"})

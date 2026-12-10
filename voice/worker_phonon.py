"""Phonon 31M (Gradium) worker: CPU only (no GPU backend on Windows), q8_0, 6 threads.

Expression (researched + measured Dec 10 2026; ptts 0.8.4 has no emotion/SSML/tags, no cloning,
and CFG needs voice source audio we don't have):
- Speed uses the model's own `duration_delta` condition (pace changes, pitch doesn't). It used to
  resample, which also shifted the pitch.
- The text normalizer turns "..." into "." and deletes dashes, so both would be lost. Here they
  become real pauses: "..." = a hesitation (the part before it ends open, with a comma) followed
  by PAUSE_ELLIPSIS of silence; a dash between words = a short beat (PAUSE_DASH).
"""
import re
import sys
import time

import numpy as np
import ptts

PAUSE_ELLIPSIS = 0.42   # seconds
PAUSE_DASH = 0.20
_cur_delta = None


def speed_to_delta(speed: float) -> float:
    """App speed (1.0 = normal) -> duration_delta. Measured: -0.4 = 1.33x faster, +0.3 = 1.2x slower;
    large values make speech less reliable, so it is clamped."""
    if abs(speed - 1.0) < 0.01:
        return 0.0
    return max(-0.45, min(0.6, 1.25 * (1.0 / speed - 1.0)))


def split_pauses(text: str) -> list[tuple[str, float]]:
    """'Well... sir... did I hear you?' -> [('Well,', .42), ('sir,', .42), ('did I hear you?', 0)]"""
    t = text.replace("…", "...")
    t = re.sub(r"\s*(—|–|(?<=\s)--?(?=\s))\s*", " \x01 ", t)   # dashes between words
    t = re.sub(r"\.{3,}", " \x02 ", t)
    parts: list[tuple[str, float]] = []
    for chunk in re.split(r"(\x01|\x02)", t):
        if chunk in ("\x01", "\x02"):
            if parts:
                txt, _ = parts[-1]
                gap = PAUSE_DASH if chunk == "\x01" else PAUSE_ELLIPSIS
                if txt and txt[-1] not in ",?!.":
                    txt += ","          # keep the voice open (continuing), not a full-stop fall
                parts[-1] = (txt, max(parts[-1][1], gap))
            continue
        c = chunk.strip()
        if re.search(r"\w", c):
            parts.append((c, 0.0))
    return parts or [(text, 0.0)]


def render(tts, text: str, voice: str, speed: float):
    global _cur_delta
    d = speed_to_delta(speed)
    if d != _cur_delta:
        tts.set_conditions({"duration_delta": d, "num_speakers": "1"})
        _cur_delta = d
    sr = tts.sample_rate
    out = []
    parts = split_pauses(text)
    for i, (t, gap) in enumerate(parts):
        out.append(np.asarray(tts.synth(t, voice=voice), dtype=np.float32))
        if gap and i < len(parts) - 1:
            out.append(np.zeros(int(sr * gap), dtype=np.float32))
        elif gap:                       # ends on "..." -> leave the pause after it too
            out.append(np.zeros(int(sr * gap * 0.6), dtype=np.float32))
    return np.concatenate(out), sr


if __name__ == "__main__":
    from worker_common import serve

    port = int(sys.argv[1])
    t0 = time.time()
    ptts.set_num_threads(6)          # one per physical core: faster than the library default (12)
    tts = ptts.TTS(lang="en", quant="q8_0")

    def synth(text, voice, speed):
        return render(tts, text, voice or "Harper", speed)

    for v in ("Harper", "Miles"):
        synth("Ready.", v, 1.0)      # warm up (first use of a voice downloads/loads it)
    print(f"phonon loaded in {time.time() - t0:.1f}s", flush=True)
    serve(port, synth, {"engine": "phonon", "device": "cpu"})

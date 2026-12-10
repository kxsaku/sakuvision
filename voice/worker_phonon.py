"""Phonon 31M (Gradium) worker: CPU only (no GPU backend on Windows), q8_0, 6 threads.

Expression (researched + measured Dec 10 2026; ptts 0.8.4 has no emotion/SSML/tags, no cloning,
and CFG needs voice source audio we don't have):
- Speed uses the model's own `duration_delta` condition (pace changes, pitch doesn't). It used to
  resample, which also shifted the pitch.
- The text normalizer turns "..." into "." and deletes dashes, so both would be lost. Here they
  become real pauses: "..." = a hesitation (the part before it ends open, with a comma) followed
  by PAUSE_ELLIPSIS of silence; a dash between words = a short beat (PAUSE_DASH).
- Fillers (uh, um, erm, hmm): said in-line they come out too short ("er" ~60 ms) or too high
  ("hmm" +2 st). Research: real fillers ~0.4-0.5 s, low and flat in pitch, straight after the
  previous word, then a short beat. So each is synthesized alone and reshaped with Praat
  (pitch median -2 st, range x0.35, stretched to FILLER_LEN), joined 40 ms after the phrase before
  it and FILLER_GAP before the rest. Brandon ear-tested Dec 10: uh/um/erm/hmm pass, "er" fails
  (it is said as "uh").
"""
import re
import sys
import time

import numpy as np
import ptts

try:
    import parselmouth
    from parselmouth.praat import call as praat
except Exception:          # without Praat, fillers are simply spoken in-line
    parselmouth = None

PAUSE_ELLIPSIS = 0.42   # seconds
PAUSE_DASH = 0.20
_cur_delta = None
FILLER_LEN = {"uh": 0.40, "um": 0.48, "erm": 0.52, "hmm": 0.50}
FILLER_SAY = {"uh": "Uh,", "um": "Um,", "erm": "Errm,", "hmm": "Hmm,"}
FILLER_ALIAS = {"uh": "uh", "uhh": "uh", "er": "uh", "err": "uh", "um": "um", "umm": "um",
                "erm": "erm", "errm": "erm", "hmm": "hmm", "hm": "hmm", "hmmm": "hmm"}
FILLER_RX = re.compile(r"(?<![\w'-])(" + "|".join(sorted(FILLER_ALIAS, key=len, reverse=True)) + r")(?![\w'])(?!\s*-?\s*huh)(\.{2,}|\u2026|[,.!?])?\s*", re.I)
FILLER_GAP = 0.15
_median: dict[str, float] = {}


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


def _trim(a, sr, thr=0.01):
    idx = np.where(np.abs(a) > thr)[0]
    return a[max(0, idx[0] - int(.01 * sr)): idx[-1] + int(.02 * sr)] if len(idx) else a


def _voice_median(tts, voice):
    if voice not in _median:
        a = np.asarray(tts.synth("The backup ran at three, and it finished fine.", voice=voice), dtype=np.float64)
        f = parselmouth.Sound(a, tts.sample_rate).to_pitch().selected_array["frequency"]
        _median[voice] = float(np.median(f[f > 0])) if (f > 0).any() else 200.0
    return _median[voice]


def _filler(tts, kind, voice):
    sr = tts.sample_rate
    a = _trim(np.asarray(tts.synth(FILLER_SAY[kind], voice=voice), dtype=np.float64), sr)
    fac = max(0.8, min(2.2, FILLER_LEN[kind] / (len(a) / sr)))
    out = praat(parselmouth.Sound(a, sr), "Change gender", 75, 600, 1.0,
                _voice_median(tts, voice) * 2 ** (-2 / 12), 0.35, fac)
    b = out.values[0].astype(np.float32)
    n = int(.03 * sr)
    b[:n] *= np.linspace(0, 1, n)
    b[-n:] *= np.linspace(1, 0, n)
    return b


def split_fillers(text: str) -> list[tuple[str, str, bool]]:
    """'ran at, uh, three.' -> [('text','ran at,',F), ('filler','uh',F), ('text','three.',F)]; the bool = "..." after it"""
    out, pos = [], 0
    for m in FILLER_RX.finditer(text):
        before = text[pos:m.start()].strip()
        if before:
            if before[-1] not in ",.?!":
                before += ","
            out.append(("text", before, False))
        out.append(("filler", FILLER_ALIAS[m.group(1).lower()], bool(m.group(2) and m.group(2)[0] in ".\u2026" and len(m.group(2)) > 1)))
        pos = m.end()
    rest = text[pos:].strip()
    if rest:
        out.append(("text", rest, False))
    return out


def render(tts, text: str, voice: str, speed: float):
    if parselmouth is not None and FILLER_RX.search(text):
        sr = tts.sample_rate
        pieces = []
        items = split_fillers(text)
        for i, (kind, val, long_gap) in enumerate(items):
            if kind == "filler":
                pieces.append(np.zeros(int(.04 * sr), np.float32))
                pieces.append(_filler(tts, val, voice))
                if i < len(items) - 1:
                    gap = PAUSE_ELLIPSIS if long_gap else FILLER_GAP
                    pieces.append(np.zeros(int(gap * sr), np.float32))
            else:
                pieces.append(_trim(_render_plain(tts, val, voice, speed)[0], sr))
        return np.concatenate(pieces), sr
    return _render_plain(tts, text, voice, speed)


def _render_plain(tts, text: str, voice: str, speed: float):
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

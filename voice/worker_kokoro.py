import sys, time
import numpy as np, torch
from kokoro import KPipeline
from worker_common import serve

port = int(sys.argv[1])
t0 = time.time()
dev = "cuda" if torch.cuda.is_available() else "cpu"
pipes = {"a": KPipeline(lang_code="a", device=dev)}   # American English; British loaded on first use


def synth(text, voice, speed):
    lang = voice[0] if voice[0] in "ab" else "a"
    if lang not in pipes:
        pipes[lang] = KPipeline(lang_code=lang, device=dev)
    chunks = [a for _, _, a in pipes[lang](text, voice=voice, speed=speed)]
    audio = np.concatenate([c.cpu().numpy() if hasattr(c, "cpu") else np.asarray(c) for c in chunks]) if chunks else np.zeros(1)
    return audio, 24000


synth("Ready.", "af_heart", 1.0)  # warm up
print(f"kokoro loaded on {dev} in {time.time() - t0:.1f}s", flush=True)
serve(port, synth, {"engine": "kokoro", "device": dev})

"""Ming-3.0-tts-0.5B worker on the GTX 1060 (Pascal: no bf16). Mixed precision:
main model fp32 on GPU, VAE decoder transformer fp16, audio encoder fp32 on CPU
(the repo's hard-coded bf16 was patched to env MING_DTYPE, default float32).
~1.75x slower than real time on this card; ~3.5 GB VRAM."""
import os, sys, time
REPO = r"D:\SakuVoice\ming\Ming-3.0-tts"
SNAP = r"D:\SakuVoice\hf\hub\models--inclusionAI--Ming-3.0-tts-0.5B\snapshots\ffd36ab5764c39c7e5565dfed66a3aeeced58ab9"
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from worker_common import serve   # before chdir
sys.path.insert(0, REPO); os.chdir(REPO)
import numpy as np, torch
from loguru import logger; logger.remove(); logger.add(sys.stderr, level="WARNING")
from ming_tts import MingTTS

port = int(sys.argv[1])


def _cast(x, dt, dev=None):
    if torch.is_tensor(x) and x.is_floating_point():
        return x.to(device=dev or x.device, dtype=dt)
    if isinstance(x, tuple):
        return tuple(_cast(i, dt, dev) for i in x)
    if isinstance(x, list):
        return [_cast(i, dt, dev) for i in x]
    if isinstance(x, dict) or hasattr(x, "last_hidden_state"):
        for k in list(x.keys()):
            x[k] = _cast(x[k], dt, dev)
        return x
    return x


def load_mixed():
    from transformers import AutoTokenizer
    from spkemb_extractor import SpkembExtractor
    from modeling_bailingmm import BailingMMNativeForConditionalGeneration as M
    obj = MingTTS.__new__(MingTTS)
    model = M.from_pretrained(SNAP, torch_dtype=torch.float32, low_cpu_mem_usage=True).eval()
    enc = model.audio.encoder; model.audio.encoder = None
    model.audio.decoder.decoder.half()
    model.to("cuda:0"); model.audio.encoder = enc
    enc.register_forward_pre_hook(lambda mod, args: _cast(args, torch.float32, "cpu"))
    enc.register_forward_hook(lambda mod, args, out: _cast(out, torch.float32, "cuda:0"))
    d = model.audio.decoder.decoder
    d.register_forward_pre_hook(lambda mod, args, kw: (_cast(args, torch.float16), _cast(kw, torch.float16)), with_kwargs=True)
    d.register_forward_hook(lambda mod, args, out: _cast(out, torch.float32))
    model.tokenizer = AutoTokenizer.from_pretrained(SNAP, trust_remote_code=True)
    obj.model = model; obj.device = "cuda:0"; obj.local_path = SNAP
    obj.sample_rate = model.config.audio_tokenizer_config.sample_rate; obj.patch_size = model.patch_size
    obj.spkemb_extractor = SpkembExtractor(os.path.join(SNAP, "campplus.onnx"))
    obj.text_normalization = False; obj._normalizer = None; obj.cache_prompts = True; obj._prompt_cache = {}
    return obj


t0 = time.time()
torch.manual_seed(1895)
m = load_mixed()
CLONES = {"clone_af_heart": (r"D:\SakuVoice\samples\kokoro_af_heart_prompt.wav",
                             "Good morning. The weather today is mild and sunny, with a light breeze coming in from the coast.")}


def stretch(a, speed):
    if abs(speed - 1.0) < 0.01:
        return a
    n = max(1, int(len(a) / speed))
    return np.interp(np.linspace(0, len(a) - 1, n), np.arange(len(a)), a).astype(np.float32)


def synth(text, voice, speed):
    voice = voice or "US_Emma"
    if voice in CLONES:
        wav_path, ptxt = CLONES[voice]
        kw = dict(task="TTS", language_id="English", prompt_wav_path=wav_path, prompt_text=ptxt, use_spk_emb=True)
    else:
        kw = dict(task="IP", controls={"ip": voice}, use_zero_spk_emb=True)
    with torch.inference_mode():
        w = m.synthesize(text=text, **kw)
    a = w.float().cpu().reshape(-1).numpy()
    if a.size < m.sample_rate * 0.4 or not np.isfinite(a).all():   # known: occasional silent/NaN output
        raise RuntimeError(f"bad output ({a.size} samples)")
    peak = float(np.abs(a).max())
    if peak > 1.0:
        a = a / peak
    return stretch(a, speed), m.sample_rate


synth("Ready.", "US_Emma", 1.0)
print(f"ming loaded in {time.time() - t0:.1f}s, vram {torch.cuda.max_memory_allocated() / 2**20:.0f} MB", flush=True)
serve(port, synth, {"engine": "ming", "device": "cuda"})

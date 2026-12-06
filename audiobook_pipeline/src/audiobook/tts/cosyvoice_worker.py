"""Keep the official CosyVoice runtime isolated from the Qwen environment."""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path


_PROMPT = "You are a helpful assistant.<|endofprompt|>"
_LOCALES_PATH = Path(__file__).resolve().parents[1] / "locales.json"
_LOCALES_CACHE: dict[str, dict[str, str]] | None = None


def _t(key: str) -> str:
    global _LOCALES_CACHE
    if _LOCALES_CACHE is None:
        try:
            _LOCALES_CACHE = json.loads(_LOCALES_PATH.read_text(encoding="utf-8"))
        except OSError:
            _LOCALES_CACHE = {}
    entry = _LOCALES_CACHE.get(key)
    if not entry:
        return key
    raw = os.environ.get("YUTING_LANG", "").strip().lower().replace("_", "-")
    if not raw:
        lang = "zh-Hans"
    elif raw.startswith(("zh-hant", "zh-tw", "zh-hk", "zh-mo")):
        lang = "zh-Hant"
    elif raw.startswith("zh"):
        lang = "zh-Hans"
    elif raw.startswith("pt"):
        lang = "pt-BR"
    else:
        lang = next((code for code in ("en", "ja", "ko", "es", "fr", "de", "it") if raw == code or raw.startswith(f"{code}-")), "en")
    return entry.get(lang) or entry.get("en") or entry.get("zh-Hans") or key


def _load_official_model(model_dir: Path, torch):
    from cosyvoice.cli.cosyvoice import AutoModel
    from cosyvoice.llm.llm import Qwen2Encoder
    from transformers import Qwen2Config, Qwen2ForCausalLM
    from transformers.modeling_utils import no_init_weights

    initialize = Qwen2Encoder.__init__

    def initialize_from_config(encoder, pretrain_path):
        torch.nn.Module.__init__(encoder)
        config = Qwen2Config.from_pretrained(pretrain_path, local_files_only=True)
        # The official loader strictly replaces every parameter with the RL checkpoint.
        with no_init_weights():
            encoder.model = Qwen2ForCausalLM(config)

    Qwen2Encoder.__init__ = initialize_from_config
    try:
        return AutoModel(model_dir=str(model_dir))
    finally:
        Qwen2Encoder.__init__ = initialize


def _skip_unused_text_logits(engine) -> None:
    encoder = engine.llm.llm
    backbone = encoder.model.model

    def forward_one_step(xs, masks, cache=None):
        # CosyVoice has a separate speech decoder and never reads Qwen's text logits.
        output = backbone(
            inputs_embeds=xs,
            attention_mask=masks[:, -1, :],
            past_key_values=cache,
            return_dict=True,
            use_cache=True,
        )
        return output.last_hidden_state, output.past_key_values

    encoder.forward_one_step = forward_one_step


def _accelerate_flow(engine, torch) -> None:
    # The vocoder requires operations that Metal may not support.
    if not torch.backends.mps.is_available():
        return

    native_inference = engine.flow.inference
    device = torch.device("mps")
    try:
        engine.flow.to(device)
    except (RuntimeError, NotImplementedError):
        engine.flow.to("cpu")
        return

    def infer_on_metal(**args):
        try:
            metal_args = {
                name: value.to(device) if isinstance(value, torch.Tensor) else value
                for name, value in args.items()
            }
            mel, cache = native_inference(**metal_args)
            return mel.cpu(), cache
        except (RuntimeError, NotImplementedError):
            print(_t("cosyvoice.cpu_fallback"), file=sys.stderr, flush=True)
            engine.flow.to("cpu")
            engine.flow.inference = native_inference
            return native_inference(**args)

    engine.flow.inference = infer_on_metal


def serve(model_dir: Path, reference: Path, scratch: Path) -> None:
    # Libraries may print progress. Reserve the original stdout for replies.
    protocol = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

    import numpy as np
    import soundfile as sf
    import torch

    torch.set_num_threads(min(os.cpu_count() or 1, 6))
    torch.set_num_interop_threads(1)
    sample_rate = 24000
    result = subprocess.run([
        "ffmpeg", "-nostdin", "-v", "error", "-protocol_whitelist", "file",
        "-i", str(reference), "-map", "0:a:0", "-t", "30.05", "-ac", "1",
        "-ar", str(sample_rate), "-f", "f32le", "pipe:1",
    ], capture_output=True, check=True)
    reference_samples = np.frombuffer(result.stdout, dtype="<f4")
    if reference_samples.size < sample_rate // 2:
        raise ValueError(_t("cosyvoice.ref_too_short"))
    truncated = reference_samples.size > 30 * sample_rate

    print(_t("cosyvoice.loading"), file=sys.stderr, flush=True)
    model = _load_official_model(model_dir, torch)
    _skip_unused_text_logits(model.model)
    _accelerate_flow(model.model, torch)
    print(_t("cosyvoice.ready"), file=sys.stderr, flush=True)

    reference_wav = str(scratch / "reference.wav")
    sf.write(reference_wav, reference_samples[:30 * sample_rate], sample_rate, subtype="FLOAT")
    prepared_prompt = None
    for line in sys.stdin:
        try:
            request = json.loads(line)
            ref_text = None if truncated else request["ref_text"]
            prompt = _PROMPT + (ref_text or "")
            if prepared_prompt != prompt:
                model.add_zero_shot_spk(prompt, reference_wav, "author")
                prepared_prompt = prompt

            torch.manual_seed(request["seed"])
            text = request["text"]
            if ref_text:
                chunks = model.inference_zero_shot(text, prompt, reference_wav, zero_shot_spk_id="author")
            else:
                chunks = model.inference_cross_lingual(_PROMPT + text, reference_wav, zero_shot_spk_id="author")
            parts = [chunk["tts_speech"].flatten().cpu().numpy() for chunk in chunks]
            if not parts or not any(part.size for part in parts):
                raise RuntimeError(_t("cosyvoice.no_speech"))
            sf.write(request["output"], np.concatenate(parts), sample_rate)
            print("{}", file=protocol)
        except Exception as error:
            print(json.dumps({"error": str(error)}, ensure_ascii=False), file=protocol)


if __name__ == "__main__":
    command, *args = sys.argv[1:]
    if command == "check":
        import cosyvoice.dataset.processor
        import matcha.models.components.flow_matching
        from cosyvoice.cli.cosyvoice import AutoModel
    elif command == "serve":
        serve(*map(Path, args))
    else:
        raise SystemExit(f"Unknown command: {command}")

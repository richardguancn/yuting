from __future__ import annotations

import fcntl
import hashlib
import json
import os
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path

import numpy as np
import soundfile as sf

from ..i18n import t
from .base import SynthesisResult


COSYVOICE_MODEL_ID = "FunAudioLLM/Fun-CosyVoice3-0.5B-2512_RL"
_UPSTREAM_REPO = "FunAudioLLM/Fun-CosyVoice3-0.5B-2512"
_UPSTREAM_REVISION = "29e01c4e8d000f4bcd70751be16fa94bf3d85a18"
_RL_SHA256 = "74d34b01a80c7154670ae75ac372d1b1712c78bceae9f467eb9f1f6f61ec764f"
_COSYVOICE_REVISION = "074ca6dc9e80a2f424f1f74b48bdd7d3fea531cc"
_MATCHA_REVISION = "dd9105b34bf2be2230f4aa1e4769fb586a3c824e"
_WORKER = Path(__file__).with_name("cosyvoice_worker.py")
_MODEL_FILES = (
    "llm.rl.pt", "flow.pt", "hift.pt", "campplus.onnx", "speech_tokenizer_v3.onnx",
    "cosyvoice3.yaml", "CosyVoice-BlankEN/config.json", "CosyVoice-BlankEN/merges.txt",
    "CosyVoice-BlankEN/tokenizer_config.json", "CosyVoice-BlankEN/vocab.json",
)
_REQUIREMENTS = (
    "torch==2.5.1", "torchaudio==2.5.1", "transformers==4.51.3", "numpy<2",
    "onnxruntime>=1.18,<1.24", "conformer==0.3.2", "diffusers==0.29.0",
    "hyperpyyaml==1.2.3", "inflect==7.3.1", "librosa==0.10.2", "omegaconf==2.3.0",
    "protobuf<6", "soundfile>=0.12", "x-transformers==2.11.24", "modelscope",
    "openai-whisper==20250625", "hydra-core", "pyworld==0.3.4", "pyarrow==18.1.0",
    "matplotlib<3.10", "rich==13.7.1", "lightning==2.2.4", "pytorch-lightning==2.2.4",
    "torchmetrics==1.4.3", "setuptools==80.9.0", "gdown==5.1.0", "wget==3.2",
)


def _runtime_dir() -> Path:
    override = os.environ.get("YUTING_COSYVOICE_DIR")
    if override:
        return Path(override).expanduser().resolve()
    project = Path(__file__).resolve().parents[3]
    if (project / "pyproject.toml").is_file():
        return project / ".cosyvoice3"
    return Path.home() / "Library" / "Caches" / "YuTing" / "cosyvoice3"


def _worker_env(runtime: Path) -> dict[str, str]:
    env = os.environ.copy()
    env.pop("PYTHONPATH", None)
    env.pop("PYTHONHOME", None)
    env.update(
        HF_HUB_OFFLINE="1",
        TRANSFORMERS_OFFLINE="1",
        TOKENIZERS_PARALLELISM="false",
        PYTORCH_ENABLE_MPS_FALLBACK="1",
        PYTHONPATH=os.pathsep.join(str(runtime / name) for name in ("source", "matcha")),
        NUMBA_CACHE_DIR=str(runtime / "numba"),
        MPLCONFIGDIR=str(runtime / "matplotlib"),
        MODELSCOPE_CACHE=str(runtime / "modelscope"),
        HF_HOME=str(runtime / "huggingface"),
    )
    return env


def _prepare_source(runtime: Path, folder: str, repo: str, revision: str, package: str) -> None:
    destination = runtime / folder / package
    if (destination / "__init__.py").exists() or destination.is_dir():
        return
    url = f"https://codeload.github.com/{repo}/tar.gz/{revision}"
    with tempfile.TemporaryDirectory(prefix="source-", dir=runtime) as temporary:
        staging = Path(temporary)
        archive = staging / "source.tar.gz"
        with urllib.request.urlopen(url, timeout=30) as response, archive.open("wb") as file:
            shutil.copyfileobj(response, file)
        with tarfile.open(archive) as tar:
            tar.extractall(staging, filter="data")
        source = next(path for path in staging.iterdir() if path.is_dir()) / package
        destination.parent.mkdir(parents=True, exist_ok=True)
        source.rename(destination)


def prepare_cosyvoice(source: Path | None = None) -> tuple[Path, Path]:
    """Install the official RL checkpoint and its isolated runtime."""
    runtime = _runtime_dir() / "official"
    runtime.mkdir(parents=True, exist_ok=True)
    python = runtime / ".venv" / "bin" / "python"
    model = runtime / "model"
    with (runtime / "setup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if (python.is_file() and (model / "ready.json").is_file()
                and all((model / name).is_file() for name in _MODEL_FILES)):
            return python, model

        print(t("cosyvoice.preparing"), flush=True)
        _prepare_source(runtime, "source", "QwenAudio/CosyVoice", _COSYVOICE_REVISION, "cosyvoice")
        _prepare_source(runtime, "matcha", "shivammehta25/Matcha-TTS", _MATCHA_REVISION, "matcha")
        if not python.is_file():
            uv = shutil.which("uv")
            if not uv:
                raise RuntimeError(t("cosyvoice.uv_missing_install"))
            subprocess.run([uv, "venv", "--python", "3.11", str(python.parents[1])], check=True)

        env = _worker_env(runtime)
        try:
            subprocess.run([str(python), "-P", str(_WORKER), "check"], env=env, check=True)
        except subprocess.CalledProcessError:
            uv = shutil.which("uv")
            if not uv:
                raise RuntimeError(t("cosyvoice.uv_missing_repair")) from None
            subprocess.run([
                uv, "pip", "install", "--cache-dir", str(runtime / "uv-cache"),
                "--python", str(python), *_REQUIREMENTS,
            ], check=True)
            subprocess.run([str(python), "-P", str(_WORKER), "check"], env=env, check=True)

        if source is None:
            from huggingface_hub import snapshot_download

            source = Path(snapshot_download(
                _UPSTREAM_REPO,
                revision=_UPSTREAM_REVISION,
                allow_patterns=list(_MODEL_FILES),
            ))

        with (source / "llm.rl.pt").open("rb") as weights:
            if hashlib.file_digest(weights, "sha256").hexdigest() != _RL_SHA256:
                raise ValueError(t("cosyvoice.checksum_failed"))

        with tempfile.TemporaryDirectory(prefix="prepare-", dir=runtime) as folder:
            staged = Path(folder) / "model"
            for name in _MODEL_FILES:
                original = (source / name).resolve(strict=True)
                destination = staged / name
                destination.parent.mkdir(parents=True, exist_ok=True)
                try:
                    os.link(original, destination)
                except OSError:
                    shutil.copy2(original, destination)
            # The official loader expects this filename. Point it at the verified RL weights.
            (staged / "llm.pt").symlink_to("llm.rl.pt")
            (staged / "ready.json").write_text(
                json.dumps({"model": COSYVOICE_MODEL_ID, "revision": _UPSTREAM_REVISION}),
                encoding="utf-8",
            )
            if model.exists():
                shutil.rmtree(model)
            staged.rename(model)
    return python, model


class CosyVoiceProvider:
    sample_rate = 24000

    def __init__(self, ref_audio: Path, ref_text: str | None = None) -> None:
        self.ref_audio = ref_audio.resolve()
        self.ref_text = ref_text
        self._process: subprocess.Popen[str] | None = None
        self._scratch: tempfile.TemporaryDirectory[str] | None = None

    def _start(self) -> None:
        python, model = prepare_cosyvoice()
        self._scratch = tempfile.TemporaryDirectory(prefix="yuting-cosyvoice-")
        self._process = subprocess.Popen(
            [str(python), "-P", "-u", str(_WORKER), "serve",
             str(model), str(self.ref_audio), self._scratch.name],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8",
            env=_worker_env(model.parent),
        )

    def synthesize(
        self,
        text: str,
        *,
        instruct: str = "",
        language: str = "chinese",
        seed: int = 42,
    ) -> SynthesisResult:
        if self._process is None:
            self._start()
        process = self._process
        scratch = self._scratch
        assert process is not None and scratch is not None
        assert process.stdin is not None and process.stdout is not None
        output = Path(scratch.name) / "sentence.wav"
        request = {"text": text, "ref_text": self.ref_text, "seed": seed, "output": str(output)}
        try:
            process.stdin.write(json.dumps(request, ensure_ascii=False) + "\n")
            process.stdin.flush()
            line = process.stdout.readline()
        except (BrokenPipeError, OSError) as error:
            raise RuntimeError(t("cosyvoice.pipe_broken")) from error
        if not line:
            raise RuntimeError(t("cosyvoice.stopped"))
        response = json.loads(line)
        if response.get("error"):
            raise RuntimeError(t("cosyvoice.synth_failed", error=response["error"]))
        audio, rate = sf.read(output, dtype="float32")
        output.unlink()
        if (rate != self.sample_rate or audio.ndim != 1 or not audio.size
                or not np.isfinite(audio).all() or not np.any(audio)):
            raise RuntimeError(t("cosyvoice.invalid_audio"))
        return SynthesisResult(audio, rate)

    def unload(self) -> None:
        if self._process is not None:
            if self._process.stdin is not None:
                self._process.stdin.close()
            try:
                self._process.wait(timeout=0.4)
            except subprocess.TimeoutExpired:
                self._process.terminate()
                try:
                    self._process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    self._process.kill()
                    self._process.wait()
            if self._process.stdout is not None:
                self._process.stdout.close()
            self._process = None
        if self._scratch is not None:
            self._scratch.cleanup()
            self._scratch = None

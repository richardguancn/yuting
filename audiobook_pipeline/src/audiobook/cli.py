from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import signal
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Optional

import numpy as np
import soundfile as sf

from .audio_packager import encode_m4a_loudnorm, synthesize_alignment_chapter, write_json_atomically
from .i18n import emit_event, t
from .intro_generator import generate_book_intros
from .models import DEFAULT_TTS_ENGINE
from .pipeline import parse_book_to_alignments, restore_epub_illustrations, sync_intro_chapters, verify_book_package
from .preset_voices import PRESET_VOICE_LABELS
from .preview import write_preview_html
from .public_voice import find_public_author_voice
from .reading_text import READING_TEXT_VERSION
from .server import run_server
from .text_normalizer import classify_prosody, normalize_for_tts
from .tts.cosyvoice import CosyVoiceProvider, prepare_cosyvoice
from .tts.mlx_qwen import (
    DEFAULT_CUSTOM_VOICE_MODEL,
    DEFAULT_VOICE_CLONE_MODEL,
    QwenCustomVoiceProvider,
    QwenVoiceCloneProvider,
)
from .voice_resolver import ResolvedVoicePlan, resolve_book_voice

_DEFAULT_TEMPERATURE = 0.65
_DEFAULT_TOP_P = 0.9
_DEFAULT_REPETITION_PENALTY = 1.05


def _sampling_signature(args: argparse.Namespace) -> Optional[str]:
    temp = getattr(args, "temperature", _DEFAULT_TEMPERATURE)
    top_p = getattr(args, "top_p", _DEFAULT_TOP_P)
    rep = getattr(args, "repetition_penalty", _DEFAULT_REPETITION_PENALTY)
    if (
        abs(temp - _DEFAULT_TEMPERATURE) < 1e-6
        and abs(top_p - _DEFAULT_TOP_P) < 1e-6
        and abs(rep - _DEFAULT_REPETITION_PENALTY) < 1e-6
    ):
        return None
    return f"t={temp:.3f},p={top_p:.3f},r={rep:.3f}"


def _add_model_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--tts-engine", choices=["cosyvoice3-rl", "qwen"], default=DEFAULT_TTS_ENGINE,
                        help="合成模型（默认 CosyVoice 3 RL，无作者原声时使用 Qwen 备用音色）")
    parser.add_argument("--custom-model", default="", help=f"内置音色模型 ID（默认 {DEFAULT_CUSTOM_VOICE_MODEL}）")
    parser.add_argument("--clone-model", default="", help=f"声音克隆模型 ID（默认 {DEFAULT_VOICE_CLONE_MODEL}）")
    parser.add_argument("--clone-strategy", choices=["auto", "xvector", "icl"], default="auto")
    parser.add_argument("--target-lang", default="chinese")
    parser.add_argument("--temperature", type=float, default=_DEFAULT_TEMPERATURE)
    parser.add_argument("--top-p", type=float, default=_DEFAULT_TOP_P)
    parser.add_argument("--repetition-penalty", type=float, default=_DEFAULT_REPETITION_PENALTY)

SAMPLE_SHOWCASE_SENTENCES = {
    "chinese": ("雨停了，小松鼠从树洞里探出头来。", "它轻声问：“我们可以出去玩了吗？”"),
    "english": ("When the rain stopped, a little squirrel peeked out of its hollow.", "It whispered, “Can we go out and play now?”"),
    "japanese": ("雨がやむと、リスが木の穴から顔を出しました。", "リスは小さな声で「もう遊びに行ってもいい？」と聞きました。"),
    "korean": ("비가 그치자 다람쥐가 나무 구멍에서 고개를 내밀었어요.", "다람쥐는 작은 목소리로 물었어요. “이제 나가서 놀아도 돼?”"),
}


def _add_llm_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--llm-base-url", default="", help="可选：OpenAI 兼容接口地址（用于润色导读）")
    parser.add_argument("--llm-api-key", default="", help="可选：LLM API Key")
    parser.add_argument("--llm-model", default="", help="可选：LLM 模型名")


def cmd_parse(args: argparse.Namespace) -> int:
    epub_path = Path(args.epub)
    book_dir = Path(args.book_dir)
    is_pdf = epub_path.suffix.lower() == ".pdf"
    gender = args.author_gender
    if args.refresh_source:
        try:
            count = restore_epub_illustrations(epub_path, book_dir, args.native_helper)
            write_preview_html(book_dir)
        except (OSError, ValueError, RuntimeError) as error:
            print(t("cli.refresh_failed", error=error), flush=True)
            return 1
        print(t("cli.refresh_done", count=count), flush=True)
        return 0
    if args.auto_intro and not is_pdf:
        generate_book_intros(
            book_dir=book_dir,
            epub_path=epub_path,
            author_gender=args.author_gender,
            ref_lang=args.ref_lang or "",
            llm_base_url=args.llm_base_url,
            llm_api_key=args.llm_api_key,
            llm_model=args.llm_model,
            force=False,
        )
    try:
        manifest = parse_book_to_alignments(
            epub_path,
            book_dir,
            author_gender=gender,
            ref_lang=args.ref_lang or None,
            custom_model_id=args.custom_model or None,
            clone_model_id=args.clone_model or None,
            clone_strategy=args.clone_strategy,
            target_lang=args.target_lang,
            tts_engine=args.tts_engine,
            native_helper=args.native_helper,
        )
    except (OSError, ValueError, RuntimeError) as error:
        print(t("cli.import_failed", error=error), flush=True)
        return 1
    if args.auto_intro and is_pdf:
        generate_book_intros(book_dir=book_dir, author_gender=gender, ref_lang=args.ref_lang or "",
                             llm_base_url=args.llm_base_url, llm_api_key=args.llm_api_key, llm_model=args.llm_model)
        sync_intro_chapters(book_dir)
    write_preview_html(book_dir)
    errs = verify_book_package(book_dir, require_audio=False)
    print(
        t(
            "cli.parse_done",
            title=manifest.title,
            author=manifest.author,
            gender=manifest.author_gender,
            count=len(manifest.chapters),
        )
    )
    print(
        t(
            "cli.default_voice_strategy",
            mode=manifest.voice_profile.mode,
            model=manifest.voice_profile.model_id,
            speaker=manifest.voice_profile.speaker,
            clone_strategy=manifest.voice_profile.clone_strategy,
        )
    )
    for ch in manifest.chapters:
        print(t("cli.chapter_line", cid=ch.id, title=ch.title, sentences=ch.sentence_count, chars=ch.char_count))
    if errs:
        print(t("cli.verify_errors"), errs)
        return 1
    return 0


def cmd_generate_intro(args: argparse.Namespace) -> int:
    book_dir = Path(args.book_dir)
    epub_path = Path(args.epub) if args.epub else None
    _, _, sources = generate_book_intros(
        book_dir=book_dir,
        epub_path=epub_path,
        author_gender=args.author_gender,
        ref_lang=args.ref_lang or "",
        llm_base_url=args.llm_base_url,
        llm_api_key=args.llm_api_key,
        llm_model=args.llm_model,
        force=args.force,
    )
    manifest = sync_intro_chapters(book_dir)
    write_preview_html(book_dir)
    errs = verify_book_package(book_dir, require_audio=False)
    print(t("cli.intro_generated", title=manifest.get("title"), count=len(manifest.get("chapters", []))))
    for ch in manifest.get("chapters", [])[:4]:
        print(t("cli.intro_chapter_line", cid=ch["id"], title=ch["title"], sentences=ch["sentence_count"]))
    if sources:
        print(t("cli.sources"), " | ".join(sources))
    if errs:
        print(t("cli.verify_errors"), errs)
        return 1
    return 0


def cmd_sync_intro(args: argparse.Namespace) -> int:
    book_dir = Path(args.book_dir)
    manifest = sync_intro_chapters(book_dir)
    write_preview_html(book_dir)
    errs = verify_book_package(book_dir, require_audio=False)
    print(t("cli.intro_synced", title=manifest.get("title"), count=len(manifest.get("chapters", []))))
    if errs:
        print(t("cli.verify_errors"), errs)
        return 1
    return 0


def _provider_for_plan(plan: ResolvedVoicePlan, args: argparse.Namespace):
    profile = plan.voice_profile
    if profile.provider == "cosyvoice3-rl" and plan.ref_audio is not None:
        return CosyVoiceProvider(plan.ref_audio, plan.ref_text)
    sampling = {
        "temperature": args.temperature,
        "top_p": args.top_p,
        "repetition_penalty": args.repetition_penalty,
    }
    if plan.ref_audio is not None:
        return QwenVoiceCloneProvider(
            ref_audio=plan.ref_audio, ref_text=plan.ref_text,
            ref_lang=plan.ref_lang or "auto", target_lang=plan.target_lang,
            use_xvector_only=(plan.clone_strategy == "xvector"),
            model_id=profile.model_id, **sampling,
        )
    return QwenCustomVoiceProvider(model_id=profile.model_id, speaker=plan.speaker or "uncle_fu", **sampling)


def cmd_sample_voices(args: argparse.Namespace) -> int:
    book_dir = Path(args.book_dir)
    out_dir = book_dir / "voice_samples"
    out_dir.mkdir(parents=True, exist_ok=True)

    manifest_path = book_dir / "book.json"
    author = json.loads(manifest_path.read_text(encoding="utf-8")).get("author") if manifest_path.is_file() else None

    def render_sample(plan: ResolvedVoicePlan, filename: str) -> None:
        provider = _provider_for_plan(plan, args)
        out_m4a = out_dir / filename
        sentences = SAMPLE_SHOWCASE_SENTENCES.get(plan.target_lang, SAMPLE_SHOWCASE_SENTENCES["chinese"])
        try:
            pieces = []
            for text in sentences:
                prosody = classify_prosody(text, "body", False)
                result = provider.synthesize(
                    normalize_for_tts(text), instruct=prosody.instruct, language=plan.target_lang,
                )
                if not result.audio.size or not np.isfinite(result.audio).all():
                    raise RuntimeError(t("cli.sample_no_speech", text=text))
                pieces.append(result.audio)
                pieces.append(np.zeros(int(result.sample_rate * 0.42), dtype=np.float32))
            with TemporaryDirectory(prefix="audiobook-voice-sample-") as folder:
                raw = Path(folder) / "sample.wav"
                sf.write(raw, np.concatenate(pieces), result.sample_rate)
                encode_m4a_loudnorm(raw, out_m4a)
        finally:
            provider.unload()
        print(t("cli.sample_generated", path=out_m4a), flush=True)

    preset_options = dict(
        book_dir=book_dir,
        author_gender=args.author_gender,
        speaker_override=args.speaker or None,
        target_lang=args.target_lang or "chinese",
        custom_model_id=args.custom_model or None,
        clone_model_id=args.clone_model or None,
        sampling_signature=_sampling_signature(args),
    )
    plan = resolve_book_voice(
        **preset_options,
        mode=args.mode,
        ref_audio_override=Path(args.ref_audio) if args.ref_audio else None,
        ref_text_override=Path(args.ref_text_file) if args.ref_text_file else None,
        ref_lang=args.ref_lang or None,
        clone_strategy_override=args.clone_strategy,
        public_author=author,
        tts_engine=args.tts_engine,
    )

    if plan.mode == "voice_clone":
        print(t("cli.sample_author_start"), flush=True)
        filename = (
            "sample_03_cosyvoice3_rl.m4a"
            if plan.voice_profile.provider == "cosyvoice3-rl"
            else "sample_01_cloned_author.m4a"
        )
        render_sample(plan, filename)
        plan = resolve_book_voice(**preset_options, mode="custom_voice")
    elif args.mode == "auto":
        print(t("cli.sample_author_missing"))

    speaker = plan.speaker or "uncle_fu"
    label = t(f"speaker.{speaker}") if speaker in PRESET_VOICE_LABELS else speaker
    print(t("cli.sample_preset_start", label=label), flush=True)
    filename = f"preset_{speaker}.m4a" if speaker in PRESET_VOICE_LABELS else "sample_02_custom_scholar.m4a"
    render_sample(plan, filename)
    write_preview_html(book_dir)
    return 0


def cmd_find_author_voice(args: argparse.Namespace) -> int:
    book_dir = Path(args.book_dir)
    manifest = json.loads((book_dir / "book.json").read_text(encoding="utf-8"))
    if find_public_author_voice(book_dir, manifest.get("author") or "") is None:
        print(t("cli.public_voice_not_found"), flush=True)
    return 0


def cmd_synthesize(args: argparse.Namespace) -> int:
    book_dir = Path(args.book_dir)
    cache_dir = book_dir / ".cache_wav"
    cache_dir.mkdir(exist_ok=True)
    with (cache_dir / "synthesis.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(t("cli.already_running"), flush=True)
            return 1
        return _synthesize_book(args, book_dir, cache_dir)


def _finished_chapter_snapshot(book_dir: Path, chapter: dict) -> dict | None:
    if chapter.get("duration_ms", 0) <= 0:
        return None
    try:
        alignment = book_dir / (chapter.get("alignment_file") or f"alignments/{chapter['id']}.json")
        audio = (book_dir / chapter["audio_file"]).stat()
        if audio.st_size <= 0:
            return None
        return {
            "alignment": hashlib.sha256(alignment.read_bytes()).hexdigest(),
            "audio": [chapter["audio_file"], audio.st_ino, audio.st_size, audio.st_mtime_ns],
            "duration_ms": chapter["duration_ms"],
            "sentence_count": chapter.get("sentence_count"),
        }
    except (KeyError, FileNotFoundError):
        return None


def _synthesize_book(args: argparse.Namespace, book_dir: Path, cache_dir: Path) -> int:
    manifest_path = book_dir / "book.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

    target_ids = (
        [c.strip() for c in args.chapters.split(",") if c.strip()]
        if args.chapters
        else [c["id"] for c in manifest["chapters"]]
    )

    gender = args.author_gender
    if gender == "unknown" and manifest.get("author_gender") in ("male", "female", "unknown"):
        gender = manifest["author_gender"]

    target_lang = args.target_lang or "chinese"
    plan = resolve_book_voice(
        book_dir=book_dir,
        author_gender=gender,
        mode=args.mode,
        speaker_override=args.speaker or None,
        ref_audio_override=Path(args.ref_audio) if args.ref_audio else None,
        ref_text_override=Path(args.ref_text_file) if args.ref_text_file else None,
        ref_lang=args.ref_lang or None,
        target_lang=target_lang,
        custom_model_id=args.custom_model or None,
        clone_model_id=args.clone_model or None,
        clone_strategy_override=args.clone_strategy,
        sampling_signature=_sampling_signature(args),
        public_author=manifest.get("author") or "",
        tts_engine=args.tts_engine,
    )

    batch_size = 1 if plan.voice_profile.provider == "cosyvoice3-rl" else max(1, args.batch_size)
    source_chapters = {chapter["id"]: chapter for chapter in manifest["chapters"]}
    version_id = hashlib.sha256(plan.voice_key.encode("utf-8")).hexdigest()[:24]
    versions = manifest.get("voice_versions", [])
    version = next((item for item in versions if item["id"] == version_id), None)
    has_original_audio = any(
        chapter.get("audio_file") and (book_dir / chapter["audio_file"]).is_file()
        for chapter in source_chapters.values()
    )
    use_original = version is None and (
        manifest.get("voice_key") == plan.voice_key
        or (not has_original_audio and not versions)
    )
    label = (t("cli.voice_author") if plan.mode == "voice_clone"
             else (t(f"speaker.{plan.speaker}") if plan.speaker in PRESET_VOICE_LABELS
                   else (plan.speaker or t("cli.voice_preset"))))
    if not use_original and version is None:
        version = {"id": version_id, "label": label, "chapters": []}
    chapters = source_chapters if use_original else {c["id"]: c for c in version["chapters"]}
    if getattr(args, "missing_only", False):
        target_ids = [cid for cid in target_ids if cid not in chapters or
                      _finished_chapter_snapshot(book_dir, chapters[cid]) is None]
    version_kind = t("cli.version_original") if use_original else t("cli.version_alternate")
    print(t("cli.selected_voice", label=label, version_kind=version_kind), flush=True)
    if not target_ids:
        print(t("cli.chapters_already_done"), flush=True)
        return 0
    print(
        t(
            "cli.voice_plan_resolved",
            mode=plan.mode,
            model=plan.voice_profile.model_id,
            speaker=plan.speaker,
        )
        + f"clone_strategy={plan.clone_strategy} | batch_size={batch_size} | voice_key={plan.voice_key}",
        flush=True,
    )

    checkpoint_path = cache_dir / "synthesis-progress.json"
    task_id = getattr(args, "task_id", "")
    checkpoint_key = [task_id, plan.voice_key, READING_TEXT_VERSION]
    completed: dict = {}
    if task_id and checkpoint_path.is_file():
        try:
            checkpoint = json.loads(checkpoint_path.read_text(encoding="utf-8"))
        except ValueError:
            checkpoint = {}
        previous_key = checkpoint.get("key") if isinstance(checkpoint, dict) else None
        if isinstance(previous_key, list) and len(previous_key) == 3 and previous_key[0] == task_id:
            if previous_key[1] != plan.voice_key:
                print(t("cli.voice_changed_abort"), flush=True)
                return 1
            if previous_key == checkpoint_key and isinstance(checkpoint.get("completed"), dict):
                completed = checkpoint["completed"]
    if task_id:
        write_json_atomically(checkpoint_path, {"key": checkpoint_key, "completed": completed})

    if use_original and target_ids and not has_original_audio:
        manifest["voice_profile"] = plan.voice_profile.to_dict()
        manifest["voice_key"] = plan.voice_key
        manifest["voice_label"] = label
        write_json_atomically(manifest_path, manifest)

    provider = None

    def load_provider():
        nonlocal provider
        if provider is None:
            provider = _provider_for_plan(plan, args)
        return provider

    progress_every = max(1, int(args.progress_every))
    try:
        for cid in target_ids:
            if cid not in source_chapters:
                raise ValueError(t("cli.chapter_not_found", cid=cid))
            if cid in completed and chapters.get(cid) and completed[cid] == _finished_chapter_snapshot(book_dir, chapters[cid]):
                print(t("cli.chapter_skip_done", cid=cid), flush=True)
                continue
            emit_event("chapter_start", chapter_id=cid)
            print(f"\n{t('cli.chapter_start', cid=cid)}", flush=True)

            def on_prog(i: int, tot: int, preview: str) -> None:
                if i == 1 or i == tot or i % progress_every == 0:
                    print(f"  [{cid}] {i}/{tot} ({i * 100 // max(1, tot)}%) - {preview}", flush=True)

            output_chapter = None
            if not use_original:
                output_chapter = {
                    **source_chapters[cid],
                    "audio_file": f"voice_versions/{version_id}/chapters/{cid}.m4a",
                    "alignment_file": f"voice_versions/{version_id}/alignments/{cid}.json",
                }
            dur_ms, rtf = synthesize_alignment_chapter(
                book_dir=book_dir,
                chapter_id=cid,
                provider=load_provider,
                voice_key=plan.voice_key,
                language=plan.target_lang,
                progress_cb=on_prog,
                batch_size=batch_size,
                live_playback_dir=args.live_playback_dir,
                output_chapter=output_chapter,
            )
            if dur_ms > 0:
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                manifest["author_gender"] = gender
                if output_chapter is None:
                    manifest["voice_profile"] = plan.voice_profile.to_dict()
                    manifest["voice_key"] = plan.voice_key
                    manifest["voice_label"] = label
                    chapter = next(c for c in manifest["chapters"] if c["id"] == cid)
                else:
                    chapters[cid] = chapter = output_chapter
                    version["chapters"] = sorted(chapters.values(), key=lambda item: item.get("index", 0))
                    versions = {item["id"]: item for item in manifest.get("voice_versions", [])}
                    versions[version_id] = version
                    manifest["voice_versions"] = list(versions.values())
                write_json_atomically(manifest_path, manifest)
                if task_id:
                    snapshot = _finished_chapter_snapshot(book_dir, chapter)
                    if snapshot is not None:
                        completed[cid] = snapshot
                        write_json_atomically(checkpoint_path, {"key": checkpoint_key, "completed": completed})
                emit_event("chapter_complete", chapter_id=cid, duration_ms=dur_ms)
                print(t("cli.chapter_complete", cid=cid, duration=dur_ms / 1000, rtf=rtf), flush=True)
            else:
                print(t("cli.chapter_skip_empty", cid=cid), flush=True)
    finally:
        if provider is not None:
            provider.unload()
    write_preview_html(book_dir)
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    book_dir = Path(args.book_dir)
    errs = verify_book_package(book_dir, require_audio=not args.no_audio)
    if errs:
        print(t("cli.verify_failed"))
        for e in errs:
            print(" -", e)
        return 1
    manifest = json.loads((book_dir / "book.json").read_text(encoding="utf-8"))
    print(t("cli.verify_passed", title=manifest["title"]))
    for ch in manifest["chapters"]:
        dur = ch["duration_ms"]
        status = f"{dur / 1000:.1f}s" if dur > 0 else t("cli.not_synthesized")
        print(t("cli.verify_chapter_line", cid=ch["id"], sentences=ch["sentence_count"], status=status, title=ch["title"]))
    return 0


def cmd_serve(args: argparse.Namespace) -> int:
    run_server(Path(args.audiobooks_dir), host=args.host, port=args.port)
    return 0


def cmd_prepare_cosyvoice(args: argparse.Namespace) -> int:
    _, model_dir = prepare_cosyvoice(Path(args.source) if args.source else None)
    print(t("cli.cosyvoice_ready", model_dir=model_dir))
    return 0


def _handle_termination(signum, _frame) -> None:
    raise SystemExit(128 + signum)


def main() -> int:
    parser = argparse.ArgumentParser(prog="audiobook", description=t("cli.description"))
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_parse = sub.add_parser("parse", help="导入 EPUB 或 PDF，保留插图并生成阅读数据")
    p_parse.add_argument("--source", "--epub", dest="epub", required=True)
    p_parse.add_argument("--native-helper", type=Path, help=argparse.SUPPRESS)
    p_parse.add_argument("--refresh-source", action="store_true", help="从原 EPUB 补回插图，保留现有正文和音频")
    p_parse.add_argument("--book-dir", required=True)
    p_parse.add_argument("--author-gender", choices=["male", "female", "unknown"], default="unknown")
    p_parse.add_argument("--ref-lang", default="")
    p_parse.add_argument("--auto-intro", action="store_true", help="自动检索权威资料并生成作者简介与全书概览")
    _add_llm_args(p_parse)
    _add_model_args(p_parse)
    p_parse.set_defaults(func=cmd_parse)

    p_intro = sub.add_parser("generate-intro", help="为书籍检索权威资料并生成作者简介（含写作背景）与全书概览")
    p_intro.add_argument("--book-dir", required=True)
    p_intro.add_argument("--epub", default="")
    p_intro.add_argument("--author-gender", choices=["male", "female", "unknown"], default="unknown")
    p_intro.add_argument("--ref-lang", default="")
    p_intro.add_argument("--force", action="store_true", help="覆盖已有导读脚本")
    _add_llm_args(p_intro)
    p_intro.set_defaults(func=cmd_generate_intro)

    p_sync_intro = sub.add_parser("sync-intro", help="将手动编辑后的 scripts 导读脚本同步到 book.json 与 alignments")
    p_sync_intro.add_argument("--book-dir", required=True)
    p_sync_intro.set_defaults(func=cmd_sync_intro)

    p_samp = sub.add_parser("sample-voices", help="生成音色对比试听样本")
    p_samp.add_argument("--book-dir", required=True)
    p_samp.add_argument("--mode", choices=["auto", "custom_voice"], default="auto")
    p_samp.add_argument("--author-gender", choices=["male", "female", "unknown"], default="unknown")
    p_samp.add_argument("--speaker", default="")
    p_samp.add_argument("--ref-audio", default="")
    p_samp.add_argument("--ref-text-file", default="")
    p_samp.add_argument("--ref-lang", default="")
    _add_model_args(p_samp)
    p_samp.set_defaults(func=cmd_sample_voices)

    p_author_voice = sub.add_parser("find-author-voice", help="查找并保存可试听的作者公开原声")
    p_author_voice.add_argument("--book-dir", required=True)
    p_author_voice.set_defaults(func=cmd_find_author_voice)

    p_syn = sub.add_parser("synthesize", help="合成指定或全部章节音频")
    p_syn.add_argument("--book-dir", required=True)
    p_syn.add_argument("--chapters", default="", help="逗号分隔的章节ID，留空则合成全书")
    p_syn.add_argument("--missing-only", action="store_true", help="只合成所选音色尚未完成的章节")
    p_syn.add_argument("--mode", choices=["auto", "custom_voice", "voice_clone"], default="auto")
    p_syn.add_argument("--author-gender", choices=["male", "female", "unknown"], default="unknown")
    p_syn.add_argument("--speaker", default="")
    p_syn.add_argument("--ref-audio", default="")
    p_syn.add_argument("--ref-text-file", default="")
    p_syn.add_argument("--ref-lang", default="")
    p_syn.add_argument("--progress-every", type=int, default=10, help="每隔多少句输出一次进度（设为 1 可实时输出）")
    p_syn.add_argument("--batch-size", type=int, default=4, help="并发批处理句数（默认 4，设为 1 可退回单句串行）")
    p_syn.add_argument("--live-playback-dir", type=Path, help="向本机播放器提供按原文排列的句子音频")
    p_syn.add_argument("--task-id", default="", help="使用相同任务编号时跳过该任务已完成的章节")
    _add_model_args(p_syn)
    p_syn.set_defaults(func=cmd_synthesize)

    p_cosy = sub.add_parser("prepare-cosyvoice", help="准备本地 CosyVoice 3 RL 模型")
    p_cosy.add_argument("--source", help="可选，已下载的官方模型目录（含 llm.rl.pt）")
    p_cosy.set_defaults(func=cmd_prepare_cosyvoice)

    p_ver = sub.add_parser("verify", help="校验有声书数据包完整性和时间轴一致性")
    p_ver.add_argument("--book-dir", required=True)
    p_ver.add_argument("--no-audio", action="store_true")
    p_ver.set_defaults(func=cmd_verify)

    p_srv = sub.add_parser("serve", help="启动面向 iOS 鱼听 App 的局域网书库同步服务")
    p_srv.add_argument("--audiobooks-dir", default=str(Path.home() / "Library" / "Application Support" / "YuTingServer" / "Audiobooks"))
    p_srv.add_argument("--host", default="0.0.0.0")
    p_srv.add_argument("--port", type=int, default=8765)
    p_srv.set_defaults(func=cmd_serve)

    args = parser.parse_args()
    signal.signal(signal.SIGTERM, _handle_termination)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())

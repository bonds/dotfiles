from __future__ import annotations

import fcntl
import json
import os
import shutil
import sys
import tempfile

from reel_summarize.config import (
    MODEL_URL,
    Config,
    resolve_model_name,
    whisper_model_path,
)
from reel_summarize.errors import ReelError
from reel_summarize.stages.audio_extract import extract_audio
from reel_summarize.stages.download import download
from reel_summarize.stages.download import fetch_metadata as fetch_ig_metadata
from reel_summarize.stages.frame_extract import extract_frames
from reel_summarize.stages.laya import filter_lines
from reel_summarize.stages.summarize import generate_summary, generate_summary_chunked
from reel_summarize.stages.transcribe import transcribe, transcribe_text
from reel_summarize.stages.vision import analyze_frames, format_vision_timeline

# YouTube platform branch: audio-only ingest, captions-first transcript with
# whisper fallback, no frames/vision, map-reduce summary for long transcripts.
# stages.youtube.fetch_metadata is aliased so it doesn't shadow the Instagram one.
from reel_summarize.stages.youtube import (
    download_audio,
    fetch_captions,
    is_youtube_url,
)
from reel_summarize.stages.youtube import (
    fetch_metadata as fetch_youtube_metadata,
)

_LOCK_PATH = os.path.expanduser("~/.cache/reel-summarize.lock")

STAGE_DIR = os.path.join(tempfile.gettempdir(), "reel-summarize-stage")
STATE_FILE = os.path.join(STAGE_DIR, "state.json")


def _ensure_model(cfg: Config, model: str, label: str):
    if cfg.backend in ("openai", "osaurus"):
        # llama.cpp loads models at server startup; Osaurus manages its own models
        return
    _ensure_ollama_model(model, cfg)


def _ensure_ollama_model(model: str, cfg: Config):
    import subprocess

    import httpx

    resp = httpx.get(f"{cfg.host}/api/tags", timeout=10)
    resp.raise_for_status()
    pulled = {m["name"] for m in resp.json().get("models", [])}
    if model in pulled:
        return

    print(f"  → pulling '{model}' (this may take a while)...", file=sys.stderr, flush=True)
    pull_proc = subprocess.run(
        ["ollama", "pull", model],
        timeout=600,
    )
    if pull_proc.returncode != 0:
        raise ReelError(f"failed to pull model '{model}'")


def _ensure_whisper_model(cfg: Config):
    path = whisper_model_path(cfg)
    if os.path.exists(path):
        return

    filename = os.path.basename(path)
    url = f"{MODEL_URL}/{filename}"
    os.makedirs(os.path.dirname(path), exist_ok=True)

    import httpx

    print(f"  → downloading whisper model '{filename}'...", file=sys.stderr, flush=True)
    with httpx.stream("GET", url, timeout=600, follow_redirects=True) as resp:
        resp.raise_for_status()
        with open(path, "wb") as f:
            for chunk in resp.iter_bytes(chunk_size=1024 * 1024):
                f.write(chunk)
    print(f"  ✓ saved to {path}", file=sys.stderr, flush=True)


def _save_state(data: dict):
    os.makedirs(STAGE_DIR, exist_ok=True)
    with open(STATE_FILE, "w") as f:
        json.dump(data, f, default=str)


def _load_state() -> dict:
    if os.path.exists(STATE_FILE):
        with open(STATE_FILE) as f:
            return json.load(f)
    return {}


def _clear_state():
    if os.path.exists(STATE_FILE):
        os.unlink(STATE_FILE)


def _acquire_lock():
    os.makedirs(os.path.dirname(_LOCK_PATH), exist_ok=True)
    lock_fd = open(_LOCK_PATH, "w")
    fcntl.flock(lock_fd, fcntl.LOCK_EX)
    return lock_fd


def _release_lock(lock_fd):
    fcntl.flock(lock_fd, fcntl.LOCK_UN)
    lock_fd.close()


def run_structured(
    url: str,
    cfg: Config,
    keep_artifacts: bool = False,
    pre_fetched_metadata: dict | None = None,
) -> dict:
    """Run the full pipeline and return structured results (no summary printed).

    Shared by the ``reel-summarize`` CLI and the ``reel-summarize-mcp`` server so
    both use a single code path. Returns author/caption (raw, may be None),
    transcript, vision timeline, duration, summary, and the resolved model names.

    If *pre_fetched_metadata* is provided (from a prior ``fetch_metadata`` call),
    the download step still runs (needed for video) but reuses the metadata
    instead of re-fetching it.
    """
    lock_fd = _acquire_lock()
    work_dir = tempfile.mkdtemp(prefix="reel-summarize-")
    _clear_state()

    is_yt = is_youtube_url(url)
    platform = "youtube" if is_yt else "instagram"

    try:
        _ensure_model(cfg, cfg.vision_model, "vision")
        _ensure_model(cfg, cfg.summarize_model, "summary")
        _ensure_whisper_model(cfg)

        def p(m):
            print(m, file=sys.stderr, flush=True)

        segments = []
        frames = []
        _vmodel = None

        if is_yt:
            # --- YouTube path: audio-only, no frames/vision -----------------
            p("→ fetching metadata...")
            metadata = pre_fetched_metadata or fetch_youtube_metadata(url)
            if metadata.get("is_live"):
                from reel_summarize.errors import DownloadError
                raise DownloadError(f"{url} is a livestream — wait until it ends, then retry")
            p("→ done metadata")

            p("→ downloading audio (yt-dlp, audio-only)...")
            src_audio = download_audio(url, work_dir)
            p("→ done audio download")
            p("→ extracting audio (16 kHz mono)...")
            audio_path = extract_audio(src_audio, work_dir)
            p("→ done audio extract")

            segments = None
            if cfg.youtube_prefer_captions:
                p("→ trying YouTube captions...")
                segments = fetch_captions(url, work_dir)
                if segments:
                    p(f"→ captions OK ({len(segments)} segments)")
                else:
                    p("→ captions unavailable/rate-limited — falling back to whisper")

            if segments is None:
                p("→ transcribing audio (whisper)...")
                segments = transcribe(audio_path, cfg)
                p(f"→ done transcribe ({len(segments)} segments)")
            transcript = transcribe_text(segments)

            # frames stays [] → analyze_frames / format_vision_timeline skipped
            vision_timeline = ""
        else:
            # --- Instagram path (unchanged behavior) -----------------------
            p("→ downloading video...")
            down = download(url, work_dir)
            video_path = down["video_path"]
            metadata = pre_fetched_metadata if pre_fetched_metadata else down["metadata"]
            p("→ done download")

            p("→ extracting audio...")
            audio_path = extract_audio(video_path, work_dir)
            p("→ done audio extract")

            p("→ extracting frames...")
            frames = extract_frames(video_path, work_dir, cfg)
            p(f"→ done frame extract ({len(frames)} frames)")

            p("→ transcribing audio (whisper)...")
            segments = transcribe(audio_path, cfg)
            transcript = transcribe_text(segments)
            p(f"→ done transcribe ({len(transcript)} chars)")

            vision_results = []
            if frames:
                _vmodel = cfg.vision_model
                p(f"→ scanning {len(frames)} frames ({_vmodel})...")
                vision_results = analyze_frames(frames, cfg)

            vision_timeline = format_vision_timeline(
                frames, vision_results, cfg.frames_per_second
            )

        if cfg.laya_enabled and segments:
            lines = [s["text"] for s in segments if s["text"]]
            kept = filter_lines(lines, cfg)
            transcript = " ".join(kept)
            p(f"→ laya pre-filter: {len(lines)} → {len(kept)} lines kept")

        author = metadata.get("author")
        caption = metadata.get("caption")
        _smodel = resolve_model_name(cfg.host, cfg)
        p(f"→ summarizing ({_smodel})...")
        summary_fn = (
            generate_summary_chunked
            if platform == "youtube" and len(transcript) > cfg.summary_max_chars
            else generate_summary
        )
        summary = summary_fn(
            transcript=transcript,
            vision_timeline=vision_timeline,
            caption=caption,
            author=author,
            cfg=cfg,
            platform=platform,
        )

        return {
            "url": url,
            "platform": platform,
            "author": author,
            "caption": caption,
            "transcript": transcript,
            "vision_timeline": vision_timeline,
            "duration": metadata.get("duration"),
            "summary": summary,
            "model": _smodel,
            "vision_model": _vmodel if frames else None,
        }

    finally:
        if not keep_artifacts:
            shutil.rmtree(work_dir, ignore_errors=True)
        _release_lock(lock_fd)


def run(url: str, cfg: Config, keep_artifacts: bool = False):
    try:
        result = run_structured(url, cfg, keep_artifacts=keep_artifacts)
    except ReelError as e:
        print(f"  ✖ {e}", file=sys.stderr, flush=True)
        sys.exit(3)
    if result["author"]:
        print(f"Posted by: {result['author']}", flush=True)
    if result["caption"]:
        print(f"Caption: {result['caption']}", flush=True)
    print(flush=True)
    print(result["summary"])


def run_stage(stage: str, url: str, cfg: Config, keep_artifacts: bool = False):
    """Run a single stage of the pipeline. Saves intermediate results to a
    shared temp directory so stages can be called incrementally."""
    lock_fd = _acquire_lock()
    state = _load_state()
    work_dir = state.get("work_dir")
    is_yt = is_youtube_url(url)
    platform = "youtube" if is_yt else "instagram"

    try:
        def p(m):
            print(m, file=sys.stderr, flush=True)

        if stage == "metadata":
            metadata = fetch_youtube_metadata(url) if is_yt else fetch_ig_metadata(url)
            author = metadata.get("author") or "unknown"
            caption = metadata.get("caption") or "(no caption)"
            if author:
                print(f"Posted by: {author}", flush=True)
            if caption:
                print(f"Caption: {caption}", flush=True)
            _save_state({"metadata": metadata})
            return

        if stage == "download":
            _ensure_model(cfg, cfg.vision_model, "vision")
            _ensure_model(cfg, cfg.summarize_model, "summary")

            state = _load_state()
            metadata = state.get("metadata") if state else None
            if not metadata:
                p("→ fetching metadata...")
                metadata = fetch_youtube_metadata(url) if is_yt else fetch_ig_metadata(url)
                author = metadata.get("author") or "unknown"
                caption = metadata.get("caption") or "(no caption)"
                if author:
                    print(f"Posted by: {author}", flush=True)
                if caption:
                    print(f"Caption: {caption}", flush=True)

            if not work_dir:
                work_dir = tempfile.mkdtemp(prefix="reel-summarize-")
                _save_state({"work_dir": work_dir, "metadata": metadata})

            if is_yt:
                p("→ downloading audio (yt-dlp, audio-only)...")
                src_audio = download_audio(url, work_dir)
                p("→ extracting audio (16 kHz mono)...")
                audio_path = extract_audio(src_audio, work_dir)
                _save_state({
                    "work_dir": work_dir,
                    "audio_path": audio_path,
                    "frames": [],
                    "metadata": metadata,
                    "platform": platform,
                })
                p("✓ download done — audio extracted (no frames for YouTube)")
                return

            p("→ downloading video...")
            down = download(url, work_dir)
            video_path = down["video_path"]

            p("→ extracting frames and audio...")
            frames = extract_frames(video_path, work_dir, cfg)
            audio_path = extract_audio(video_path, work_dir)
            _save_state({
                "work_dir": work_dir,
                "video_path": video_path,
                "audio_path": audio_path,
                "frames": frames,
                "metadata": metadata,
                "platform": platform,
            })
            p(f"✓ download done — {len(frames)} frames, audio extracted")

        elif stage == "process":
            state = _load_state()
            if not state or "work_dir" not in state:
                print("→ no prior download state found — run --stage download first", file=sys.stderr)
                sys.exit(1)

            work_dir = state["work_dir"]
            metadata = state["metadata"]
            video_path = state.get("video_path")
            audio_path = state.get("audio_path")
            frames = state.get("frames", [])
            stage_platform = state.get("platform") or platform

            if not audio_path or not os.path.exists(audio_path):
                p("→ audio not found, re-extracting...")
                audio_path = extract_audio(video_path, work_dir)

            segments = None
            if stage_platform == "youtube" and cfg.youtube_prefer_captions:
                p("→ trying YouTube captions...")
                segments = fetch_captions(url, work_dir)
                if segments:
                    p(f"→ captions OK ({len(segments)} segments)")
                else:
                    p("→ captions unavailable/rate-limited — falling back to whisper")

            if segments is None:
                _ensure_whisper_model(cfg)
                p("→ transcribing audio (whisper)...")
                segments = transcribe(audio_path, cfg)
                p(f"✓ transcription done ({len(segments)} segments)")
            transcript = transcribe_text(segments)

            if cfg.laya_enabled:
                lines = [s["text"] for s in segments if s["text"]]
                kept = filter_lines(lines, cfg)
                transcript = " ".join(kept)
                p(f"→ laya pre-filter: {len(lines)} → {len(kept)} lines kept")

            vision_results = []
            if frames:
                _vmodel = cfg.vision_model
                p(f"→ scanning {len(frames)} frames ({_vmodel})...")
                vision_results = analyze_frames(frames, cfg)

            vision_timeline = format_vision_timeline(
                frames, vision_results, cfg.frames_per_second
            )

            author = metadata.get("author") or "unknown"
            caption = metadata.get("caption") or "(no caption)"
            _smodel = resolve_model_name(cfg.host, cfg)
            p(f"→ summarizing ({_smodel})...")
            summary_fn = (
                generate_summary_chunked
                if stage_platform == "youtube" and len(transcript) > cfg.summary_max_chars
                else generate_summary
            )
            summary = summary_fn(
                transcript=transcript,
                vision_timeline=vision_timeline,
                caption=caption,
                author=author,
                cfg=cfg,
                platform=stage_platform,
            )

            if author:
                print(f"Posted by: {author}", flush=True)
            if caption:
                print(f"Caption: {caption}", flush=True)
            print(flush=True)
            print(summary)
            _clear_state()

    except ReelError as e:
        print(f"  ✖ {e}", file=sys.stderr, flush=True)
        sys.exit(3)

    finally:
        if stage == "process" or (not keep_artifacts and stage != "download"):
            if work_dir and os.path.exists(work_dir):
                shutil.rmtree(work_dir, ignore_errors=True)
        _release_lock(lock_fd)

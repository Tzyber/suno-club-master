#!/usr/bin/env python3
"""suno-club-master: Lightweight cross-platform FFmpeg club mastering CLI for AI audio."""

from __future__ import annotations

import argparse
import glob
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

VERSION = "0.3.2"

PRESET_DEFAULTS = {
    "club": -9.2,
    "streaming": -11.0,
    "clean": -10.0,
}

GENERATED_SUFFIXES = (
    " - Club Master.wav",
    " - Club Master (DeHarsh).wav",
    " - Streaming Master.wav",
    " - Streaming Master (DeHarsh).wav",
    " - Clean Master.wav",
    " - Clean Master (DeHarsh).wav",
)

MIN_GAIN_DB = -6.0
MAX_GAIN_DB = 14.0


@dataclass(frozen=True)
class LoudnessStats:
    integrated: float
    lra: float
    true_peak: float


def warn(msg: str) -> None:
    print(f"Warning: {msg}", file=sys.stderr)


def die(msg: str, code: int = 1) -> None:
    print(f"Error: {msg}", file=sys.stderr)
    raise SystemExit(code)


def check_dependencies() -> None:
    missing = [tool for tool in ("ffmpeg", "ffprobe") if shutil.which(tool) is None]
    if missing:
        tools = ", ".join(missing)
        die(
            f"Missing required tool(s): {tools}.\n"
            "Install FFmpeg and ensure it is in your PATH:\n"
            "  Windows: winget install Gyan.FFmpeg\n"
            "  macOS:   brew install ffmpeg\n"
            "  Linux:   sudo apt install ffmpeg  (or pacman -S ffmpeg)"
        )


def detect_resampler() -> tuple[str, str]:
    proc = subprocess.run(
        ["ffmpeg", "-hide_banner", "-buildconf"],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )
    output = (proc.stdout or "") + (proc.stderr or "")
    if "--enable-libsoxr" in output:
        return ":resampler=soxr", "soxr"
    return ":resampler=swr", "swr"


def build_pre_chain(preset: str, deharsh: bool) -> str:
    if preset == "clean":
        if deharsh:
            base_eq = "highpass=f=24:poles=2,equalizer=f=8200:t=q:w=2.2:g=-1.8"
        else:
            base_eq = "highpass=f=24:poles=2"
        side_eq = "highpass=f=140:poles=2"
    elif deharsh:
        base_eq = (
            "highpass=f=24:poles=2,"
            "equalizer=f=82:t=q:w=1.2:g=0.9,"
            "equalizer=f=240:t=q:w=1.4:g=-1.3,"
            "equalizer=f=3200:t=q:w=1.5:g=0.4,"
            "equalizer=f=8200:t=q:w=2.2:g=-1.8,"
            "highshelf=f=9500:t=q:w=0.7:g=0.6"
        )
        side_eq = "highpass=f=140:poles=2,highshelf=f=3500:t=q:w=0.7:g=1.2"
    else:
        base_eq = (
            "highpass=f=24:poles=2,"
            "equalizer=f=82:t=q:w=1.2:g=0.9,"
            "equalizer=f=240:t=q:w=1.4:g=-1.3,"
            "equalizer=f=3200:t=q:w=1.5:g=0.6,"
            "highshelf=f=8500:t=q:w=0.7:g=1.2"
        )
        side_eq = "highpass=f=140:poles=2,highshelf=f=3000:t=q:w=0.7:g=2.0"

    return (
        f"[0:a]aformat=sample_fmts=dblp:channel_layouts=stereo,{base_eq},"
        "pan=stereo|c0=0.5*c0+0.5*c1|c1=0.5*c0-0.5*c1,"
        "channelsplit=channel_layout=stereo[mid][side];"
        f"[side]{side_eq}[side_eq];"
        "[mid][side_eq]amerge=inputs=2,"
        "pan=stereo|c0=c0+c1|c1=c0-c1"
    )


def probe_sample_rate(input_path: Path) -> int:
    proc = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "a:0",
            "-show_entries",
            "stream=sample_rate",
            "-of",
            "default=nw=1:nk=1",
            str(input_path),
        ],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )
    if proc.returncode == 0:
        first_line = (proc.stdout or "").strip().splitlines()
        if first_line and first_line[0].isdigit():
            return int(first_line[0])
    return 48000


def parse_ebur128(stderr_text: str) -> LoudnessStats:
    idx = stderr_text.rfind("Summary:")
    section = stderr_text[idx:] if idx != -1 else stderr_text

    m_i = re.search(r"Integrated loudness:\s*I:\s*([-+]?\d+(?:\.\d+)?)\s*LUFS", section)
    m_lra = re.search(r"Loudness range:\s*LRA:\s*([-+]?\d+(?:\.\d+)?)\s*LU", section)
    m_tp = re.search(r"True peak:\s*Peak:\s*([-+]?\d+(?:\.\d+)?)\s*dBFS", section)

    if not (m_i and m_lra and m_tp):
        raise RuntimeError(
            "Could not parse EBU R128 loudness summary from FFmpeg output "
            "(input may be completely silent or unreadable)."
        )

    return LoudnessStats(
        integrated=float(m_i.group(1)),
        lra=float(m_lra.group(1)),
        true_peak=float(m_tp.group(1)),
    )


def measure_audio(input_path: Path, filter_complex: str | None = None) -> LoudnessStats:
    cmd = ["ffmpeg", "-hide_banner", "-nostats", "-i", str(input_path)]
    if filter_complex is None:
        cmd.extend(["-af", "ebur128=peak=true:framelog=quiet"])
    else:
        cmd.extend(["-filter_complex", f"{filter_complex},ebur128=peak=true:framelog=quiet"])
    cmd.extend(["-f", "null", "-"])

    proc = subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )
    if proc.returncode != 0:
        err_tail = "\n".join((proc.stderr or "").strip().splitlines()[-5:])
        raise RuntimeError(f"FFmpeg analysis failed for '{input_path}':\n{err_tail}")

    return parse_ebur128(proc.stderr or "")


def render_and_measure(
    input_path: Path,
    tmp_path: Path,
    pre_chain: str,
    resample_opt: str,
    level_in: float,
    limit_lin: float,
    os_sr: int,
    out_sr: int,
) -> LoudnessStats:
    filter_graph = (
        f"{pre_chain},"
        f"aresample={os_sr}{resample_opt},"
        f"alimiter=level_in={level_in:.4f}:level_out=1:limit={limit_lin:.5f}:"
        "attack=3:release=45:asc=true:asc_level=0.5:level=false:latency=true,"
        f"aresample={out_sr}{resample_opt}[out]"
    )

    proc = subprocess.run(
        [
            "ffmpeg",
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(input_path),
            "-filter_complex",
            filter_graph,
            "-map",
            "[out]",
            "-c:a",
            "pcm_s24le",
            "-ar",
            str(out_sr),
            str(tmp_path),
        ],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )
    if proc.returncode != 0:
        err = (proc.stderr or "").strip()
        raise RuntimeError(f"FFmpeg render failed for '{input_path}': {err}")
    if not tmp_path.exists() or tmp_path.stat().st_size == 0:
        raise RuntimeError(f"FFmpeg produced an empty file for '{input_path}'.")

    return measure_audio(tmp_path)


def normalize_key(path: Path) -> str:
    return os.path.normcase(os.path.realpath(str(path)))


def is_generated_master_name(filename: str) -> bool:
    lower = filename.lower()
    return any(lower.endswith(suffix.lower()) for suffix in GENERATED_SUFFIXES)


def expand_inputs(raw_inputs: list[str]) -> list[Path]:
    expanded: list[Path] = []
    for item in raw_inputs:
        p = Path(item)
        if p.exists():
            expanded.append(p)
            continue
        if any(ch in item for ch in ("*", "?", "[")):
            matches = sorted(m for m in glob.glob(item) if os.path.isfile(m))
            if matches:
                expanded.extend(Path(m) for m in matches)
                continue
        expanded.append(p)
    return expanded


def db_to_lin(db: float) -> float:
    return math.pow(10.0, db / 20.0)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="suno-club-master",
        description=(
            "Lightweight cross-platform FFmpeg club mastering CLI for AI audio "
            "(64-bit float, M/S near-mono sub, true 4x oversampled limiting, auto-two-pass LUFS)."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Examples:\n"
            "  suno-club-master track.wav\n"
            "  suno-club-master track.wav --deharsh\n"
            "  suno-club-master track.wav --preset streaming\n"
            "  suno-club-master *.wav --out-dir ./mastered\n"
            "  suno-club-master --analyze-only track.wav"
        ),
    )
    parser.add_argument(
        "inputs",
        nargs="+",
        metavar="INPUT",
        help="One or more input audio files (supports wildcards like *.wav on Windows too)",
    )
    parser.add_argument(
        "--preset",
        choices=("club", "streaming", "clean"),
        default="club",
        help="Mastering preset (default: club)",
    )
    parser.add_argument(
        "--deharsh",
        action="store_true",
        help="Apply -1.8 dB @ 8.2 kHz shimmer cut (and soften side/air shelves on club/streaming)",
    )
    parser.add_argument(
        "--target",
        type=float,
        default=None,
        metavar="LUFS",
        help="Override integrated loudness target in LUFS (default: preset target, e.g. -9.2)",
    )
    parser.add_argument(
        "--ceiling",
        type=float,
        default=None,
        metavar="dB",
        help="Oversampled limiter ceiling in dB (default: -1.2, targets <= -1.0 dBTP with single auto-correction pass)",
    )
    parser.add_argument(
        "--sr",
        type=int,
        default=None,
        metavar="Hz",
        help="Override output sample rate in Hz (default: preserve source sample rate)",
    )
    parser.add_argument(
        "--out",
        default=None,
        metavar="PATH",
        help="Custom output file path (single input file only)",
    )
    parser.add_argument(
        "--out-dir",
        default=None,
        metavar="DIR",
        help="Directory for mastered output files (recommended for batch mode)",
    )
    parser.add_argument(
        "-f",
        "--force",
        action="store_true",
        help="Overwrite existing output master files",
    )
    parser.add_argument(
        "--analyze-only",
        action="store_true",
        help="Measure input EBU R128 loudness and True Peak without rendering",
    )
    parser.add_argument(
        "-v",
        "--version",
        action="version",
        version=f"suno-club-master {VERSION}",
    )

    args = parser.parse_args(argv)
    args.ceiling_explicit = args.ceiling is not None
    if args.ceiling is None:
        args.ceiling = -1.2
    return args


def process_track(
    input_path: Path,
    *,
    preset: str,
    deharsh: bool,
    target_lufs: float,
    ceiling_db: float,
    ceiling_explicit: bool,
    custom_sr: int | None,
    custom_out: str | None,
    out_dir: str | None,
    force: bool,
    analyze_only: bool,
    is_batch: bool,
    pre_chain: str,
    resample_opt: str,
    resampler_name: str,
    seen_outputs: dict[str, Path],
) -> None:
    if not input_path.is_file():
        raise RuntimeError(f"File not found: {input_path}")

    if is_batch and not analyze_only and is_generated_master_name(input_path.name):
        print(f"Skipping already mastered file: {input_path}")
        return

    src_sr = probe_sample_rate(input_path)
    out_sr = custom_sr if custom_sr is not None else src_sr
    os_sr = out_sr * 4

    print("=" * 60)
    print(f"Input:   {input_path} ({src_sr} Hz)")

    raw_stats = measure_audio(input_path)
    print(
        f"Raw:     {raw_stats.integrated:.1f} LUFS | "
        f"LRA {raw_stats.lra:.1f} LU | "
        f"True Peak {raw_stats.true_peak:.1f} dBTP"
    )

    if analyze_only:
        return

    suffix_map = {
        "club": "Club Master",
        "streaming": "Streaming Master",
        "clean": "Clean Master",
    }
    suffix = suffix_map[preset]
    if deharsh:
        suffix += " (DeHarsh)"

    if custom_out is not None:
        output_path = Path(custom_out)
    elif out_dir is not None:
        output_path = Path(out_dir) / f"{input_path.stem} - {suffix}.wav"
    else:
        output_path = input_path.parent / f"{input_path.stem} - {suffix}.wav"

    output_path.parent.mkdir(parents=True, exist_ok=True)

    real_in = normalize_key(input_path)
    real_out = normalize_key(output_path)
    if real_in == real_out:
        raise RuntimeError(
            f"Output path resolves to the same file as input ({input_path}). "
            "Refusing to overwrite source audio."
        )

    if real_out in seen_outputs:
        warn(
            f"Output filename collision: '{output_path}' was already generated from "
            f"'{seen_outputs[real_out]}'. Skipping '{input_path}' to avoid overwriting."
        )
        return

    if output_path.exists() and not force:
        raise RuntimeError(
            f"Output file already exists: '{output_path}'. "
            "Use --force (-f) to overwrite."
        )

    seen_outputs[real_out] = input_path

    mode_label = f"{preset} + deharsh" if deharsh else preset
    print(
        f"Mode:    {mode_label} | Target: {target_lufs:.1f} LUFS | "
        f"Ceiling: {ceiling_db:.1f} dB | 4x OS ({os_sr} -> {out_sr} Hz, {resampler_name})"
    )
    print("Pass 1:  Measuring pre-limiter level...")

    pre_stats = measure_audio(input_path, filter_complex=pre_chain)

    delta = target_lufs - pre_stats.integrated
    proj_tp = pre_stats.true_peak + delta
    overshoot = max(0.0, proj_tp - ceiling_db)
    raw_gain = delta + 0.22 * overshoot
    clamped = raw_gain < MIN_GAIN_DB or raw_gain > MAX_GAIN_DB
    gain_db = max(MIN_GAIN_DB, min(MAX_GAIN_DB, raw_gain))
    level_in = db_to_lin(gain_db)

    if clamped:
        warn(
            f"Calculated gain hit safety clamp ({gain_db:.2f} dB). "
            "Very quiet or loud source may miss target LUFS."
        )

    eff_ceiling_db = ceiling_db
    eff_limit_lin = db_to_lin(eff_ceiling_db)

    fd, tmp_name = tempfile.mkstemp(
        prefix=".suno-club-master.",
        suffix=".wav",
        dir=str(output_path.parent),
    )
    os.close(fd)
    tmp_path = Path(tmp_name)

    try:
        print(
            f"Pass 2:  Rendering 24-bit/{out_sr}Hz master "
            f"(gain: {gain_db:.2f} dB | level_in={level_in:.4f})..."
        )
        out_stats = render_and_measure(
            input_path,
            tmp_path,
            pre_chain,
            resample_opt,
            level_in,
            eff_limit_lin,
            os_sr,
            out_sr,
        )

        # Single refinement pass if integrated loudness is outside +-0.25 LUFS
        err = target_lufs - out_stats.integrated
        if abs(err) > 0.25:
            raw_new = gain_db + err * 1.15
            refine_clamped = raw_new < MIN_GAIN_DB or raw_new > MAX_GAIN_DB
            new_gain = max(MIN_GAIN_DB, min(MAX_GAIN_DB, raw_new))
            if abs(new_gain - gain_db) >= 0.05:
                if refine_clamped:
                    warn(f"Refined gain hit safety clamp ({new_gain:.2f} dB).")
                gain_db = new_gain
                level_in = db_to_lin(gain_db)
                print(
                    f"Refine:  First pass hit {out_stats.integrated:.1f} LUFS "
                    f"-> adjusting gain to {gain_db:.2f} dB..."
                )
                out_stats = render_and_measure(
                    input_path,
                    tmp_path,
                    pre_chain,
                    resample_opt,
                    level_in,
                    eff_limit_lin,
                    os_sr,
                    out_sr,
                )

        # Single-pass True-Peak guardrail (compensates loudness slightly, re-renders at most once)
        max_allowed_tp = (
            -1.0 if (not ceiling_explicit or ceiling_db <= -1.0) else (ceiling_db + 0.1)
        )
        if out_stats.true_peak > max_allowed_tp:
            backoff = (out_stats.true_peak - max_allowed_tp) + 0.15
            eff_ceiling_db = max(-6.0, eff_ceiling_db - backoff)
            eff_limit_lin = db_to_lin(eff_ceiling_db)
            comp_gain = max(MIN_GAIN_DB, min(MAX_GAIN_DB, gain_db + 0.5 * backoff))
            gain_db = comp_gain
            level_in = db_to_lin(gain_db)
            print(
                f"TP-Fix:  True Peak hit {out_stats.true_peak:.1f} dBTP "
                f"-> lowering ceiling to {eff_ceiling_db:.2f} dB "
                f"(gain: {gain_db:.2f} dB) and re-rendering..."
            )
            out_stats = render_and_measure(
                input_path,
                tmp_path,
                pre_chain,
                resample_opt,
                level_in,
                eff_limit_lin,
                os_sr,
                out_sr,
            )
            if out_stats.true_peak > max_allowed_tp:
                warn(
                    f"Final True Peak ({out_stats.true_peak:.1f} dBTP) still exceeds "
                    "ceiling tolerance. Consider lowering --ceiling."
                )
            if abs(target_lufs - out_stats.integrated) > 0.35:
                warn(
                    f"After True-Peak adjustment, loudness settled at "
                    f"{out_stats.integrated:.1f} LUFS (target: {target_lufs:.1f} LUFS)."
                )

        if os.name != "nt":
            try:
                os.chmod(tmp_path, 0o644)
            except OSError:
                pass

        os.replace(tmp_path, output_path)
    except BaseException:
        if tmp_path.exists():
            try:
                tmp_path.unlink()
            except OSError:
                pass
        raise

    print(
        f"Master:  {out_stats.integrated:.1f} LUFS | "
        f"LRA {out_stats.lra:.1f} LU | "
        f"True Peak {out_stats.true_peak:.1f} dBTP"
    )
    print(f"Saved:   {output_path}")


def main(argv: list[str] | None = None) -> int:
    def _handle_sigterm(_signum: int, _frame: object) -> None:
        raise SystemExit(143)

    if hasattr(signal, "SIGTERM"):
        signal.signal(signal.SIGTERM, _handle_sigterm)

    args = parse_args(argv)
    target_lufs = args.target if args.target is not None else PRESET_DEFAULTS[args.preset]

    if not (-30.0 <= target_lufs <= -3.0):
        die("Target LUFS (--target) must be between -30.0 and -3.0.")
    if not (-6.0 <= args.ceiling <= -0.1):
        die("Ceiling (--ceiling) must be between -6.0 and -0.1 dB.")
    if args.sr is not None and not (22050 <= args.sr <= 192000):
        die("Output sample rate (--sr) must be between 22050 and 192000 Hz.")

    inputs = expand_inputs(args.inputs)
    if args.out is not None and len(inputs) > 1:
        die("--out can only be used with a single input file (use --out-dir for batch mode).")

    check_dependencies()
    resample_opt, resampler_name = detect_resampler()
    pre_chain = build_pre_chain(args.preset, args.deharsh)

    if args.out_dir is not None:
        try:
            Path(args.out_dir).mkdir(parents=True, exist_ok=True)
        except OSError as exc:
            die(f"Cannot create output directory '{args.out_dir}': {exc}")

    is_batch = len(inputs) > 1
    seen_outputs: dict[str, Path] = {}

    had_errors = False
    try:
        for input_path in inputs:
            try:
                process_track(
                    input_path,
                    preset=args.preset,
                    deharsh=args.deharsh,
                    target_lufs=target_lufs,
                    ceiling_db=args.ceiling,
                    ceiling_explicit=args.ceiling_explicit,
                    custom_sr=args.sr,
                    custom_out=args.out,
                    out_dir=args.out_dir,
                    force=args.force,
                    analyze_only=args.analyze_only,
                    is_batch=is_batch,
                    pre_chain=pre_chain,
                    resample_opt=resample_opt,
                    resampler_name=resampler_name,
                    seen_outputs=seen_outputs,
                )
            except (RuntimeError, OSError) as exc:
                print(f"Error: {exc}", file=sys.stderr)
                had_errors = True
                if not is_batch:
                    return 1
    except KeyboardInterrupt:
        print("\nInterrupted.", file=sys.stderr)
        return 130

    return 1 if had_errors else 0


if __name__ == "__main__":
    raise SystemExit(main())

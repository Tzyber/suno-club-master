#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

VERSION="0.2.1"
PRESET="club"
TARGET_LUFS=""
CEILING_DB="-1.2"
CEILING_SET=0
CUSTOM_SR=""
DEHARSH=0
ANALYZE_ONLY=0
CUSTOM_OUT=""
OUT_DIR=""
INPUTS=()
TMP_OUT=""

cleanup() {
  if [[ -n "$TMP_OUT" && -f "$TMP_OUT" ]]; then
    rm -f "$TMP_OUT"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
  cat <<EOF
suno-club-master v${VERSION} - Lightweight FFmpeg Club Mastering CLI for AI Audio (Suno, Udio, etc.)

Usage:
  $(basename "$0") [options] <input1.wav> [input2.wav ...]

Options:
  --preset <name>    Mastering preset: club (default), streaming, clean
                       club:      -9.2 LUFS | Club EQ + M/S Mono Sub + Air Lift
                       streaming: -11.0 LUFS | Club EQ + M/S Mono Sub + More Headroom
                       clean:     -10.0 LUFS | 24 Hz HPF + 140 Hz Mono Sub Lock only
  --deharsh          Reduce AI high-end shimmer (-1.8 dB @ 8.2 kHz); also softens side shelf on club/streaming
  --target <LUFS>    Override integrated loudness target (e.g. -8.5, -9.2, -14.0)
  --ceiling <dB>     Oversampled limiter ceiling in dB (default: -1.2, enforces <= -1.0 dBTP)
  --sr <Hz>          Override output sample rate (default: preserve source sample rate)
  --out <path>       Custom output file path (single input file only)
  --out-dir <dir>    Directory for mastered output files (great for batch processing)
  --analyze-only     Measure input EBU R128 loudness and True Peak without rendering
  -v, --version      Show version
  -h, --help         Show this help message

Examples:
  $(basename "$0") track.wav
  $(basename "$0") track.wav --deharsh
  $(basename "$0") track.wav --preset streaming
  $(basename "$0") *.wav --out-dir ./mastered
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

warn() {
  echo "Warning: $*" >&2
}

check_deps() {
  command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is required but not installed."
  command -v ffprobe >/dev/null 2>&1 || die "ffprobe is required but not installed."
  command -v python3 >/dev/null 2>&1 || die "python3 is required but not installed."
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --preset)
      [[ $# -lt 2 ]] && die "--preset requires a value (club, streaming, clean)"
      PRESET="$2"
      shift 2
      ;;
    --deharsh)
      DEHARSH=1
      shift
      ;;
    --target)
      [[ $# -lt 2 ]] && die "--target requires a LUFS value (e.g. -9.2)"
      TARGET_LUFS="$2"
      shift 2
      ;;
    --ceiling)
      [[ $# -lt 2 ]] && die "--ceiling requires a dB value (e.g. -1.2)"
      CEILING_DB="$2"
      CEILING_SET=1
      shift 2
      ;;
    --sr)
      [[ $# -lt 2 ]] && die "--sr requires a sample rate in Hz (e.g. 44100 or 48000)"
      CUSTOM_SR="$2"
      shift 2
      ;;
    --out)
      [[ $# -lt 2 ]] && die "--out requires an output file path"
      CUSTOM_OUT="$2"
      shift 2
      ;;
    --out-dir)
      [[ $# -lt 2 ]] && die "--out-dir requires a directory path"
      OUT_DIR="$2"
      shift 2
      ;;
    --analyze-only)
      ANALYZE_ONLY=1
      shift
      ;;
    -v|--version)
      echo "suno-club-master ${VERSION}"
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        INPUTS+=("$1")
        shift
      done
      ;;
    -*)
      die "Unknown option: $1 (use --help for usage)"
      ;;
    *)
      INPUTS+=("$1")
      shift
      ;;
  esac
done

[[ ${#INPUTS[@]} -eq 0 ]] && { usage >&2; exit 1; }
[[ -n "$CUSTOM_OUT" && ${#INPUTS[@]} -gt 1 ]] && die "--out can only be used with a single input file (use --out-dir for batch mode)."

check_deps

case "$PRESET" in
  club)
    DEFAULT_TARGET="-9.2"
    ;;
  streaming)
    DEFAULT_TARGET="-11.0"
    ;;
  clean)
    DEFAULT_TARGET="-10.0"
    ;;
  *)
    die "Invalid preset '$PRESET'. Valid options: club, streaming, clean"
    ;;
esac

[[ -z "$TARGET_LUFS" ]] && TARGET_LUFS="$DEFAULT_TARGET"

# Validate numeric parameters and compute initial linear limiter ceiling
LIMIT_LIN="$(python3 - "$TARGET_LUFS" "$CEILING_DB" "$CUSTOM_SR" <<'PY'
import sys
try:
    target = float(sys.argv[1])
    ceiling = float(sys.argv[2])
except ValueError:
    sys.exit("Invalid numeric value for --target or --ceiling.")
if not (-30.0 <= target <= -3.0):
    sys.exit("Target LUFS must be between -30.0 and -3.0.")
if not (-6.0 <= ceiling <= -0.1):
    sys.exit("Ceiling must be between -6.0 and -0.1 dB.")
sr_str = sys.argv[3]
if sr_str:
    try:
        sr = int(sr_str)
    except ValueError:
        sys.exit("Invalid integer value for --sr.")
    if not (22050 <= sr <= 192000):
        sys.exit("Output sample rate (--sr) must be between 22050 and 192000 Hz.")
print(f"{10.0 ** (ceiling / 20.0):.5f}")
PY
)" || exit 1

# Detect soxr availability for oversampling (clean fallback to swr)
BUILDCONF="$(ffmpeg -hide_banner -buildconf 2>/dev/null || true)"
if grep -q -- "--enable-libsoxr" <<< "$BUILDCONF"; then
  RESAMPLE_OPT=":resampler=soxr"
  RESAMPLER_NAME="soxr"
else
  RESAMPLE_OPT=":resampler=swr"
  RESAMPLER_NAME="swr"
fi

build_pre_chain() {
  local base_eq side_eq
  if [[ "$PRESET" == "clean" ]]; then
    if [[ "$DEHARSH" -eq 1 ]]; then
      base_eq="highpass=f=24:poles=2,equalizer=f=8200:t=q:w=2.2:g=-1.8"
    else
      base_eq="highpass=f=24:poles=2"
    fi
    side_eq="highpass=f=140:poles=2"
  elif [[ "$DEHARSH" -eq 1 ]]; then
    base_eq="highpass=f=24:poles=2,\
equalizer=f=82:t=q:w=1.2:g=0.9,\
equalizer=f=240:t=q:w=1.4:g=-1.3,\
equalizer=f=3200:t=q:w=1.5:g=0.4,\
equalizer=f=8200:t=q:w=2.2:g=-1.8,\
highshelf=f=9500:t=q:w=0.7:g=0.6"
    side_eq="highpass=f=140:poles=2,highshelf=f=3500:t=q:w=0.7:g=1.2"
  else
    base_eq="highpass=f=24:poles=2,\
equalizer=f=82:t=q:w=1.2:g=0.9,\
equalizer=f=240:t=q:w=1.4:g=-1.3,\
equalizer=f=3200:t=q:w=1.5:g=0.6,\
highshelf=f=8500:t=q:w=0.7:g=1.2"
    side_eq="highpass=f=140:poles=2,highshelf=f=3000:t=q:w=0.7:g=2.0"
  fi

  printf "%s" "[0:a]aformat=sample_fmts=dblp,${base_eq},\
pan=stereo|c0=0.5*c0+0.5*c1|c1=0.5*c0-0.5*c1,\
channelsplit=channel_layout=stereo[mid][side];\
[side]${side_eq}[side_eq];\
[mid][side_eq]amerge=inputs=2,\
pan=stereo|c0=c0+c1|c1=c0-c1"
}

PRE_CHAIN="$(build_pre_chain)"

parse_ebur128() {
  local log="$1"
  local i lra tp
  i="$(awk '/Integrated loudness:/{f=1} f && /I:/{print $2; exit}' <<< "$log")"
  lra="$(awk '/Loudness range:/{f=1} f && /LRA:/{print $2; exit}' <<< "$log")"
  tp="$(awk '/True peak:/{f=1} f && /Peak:/{print $2; exit}' <<< "$log")"
  [[ -n "$i" && -n "$lra" && -n "$tp" ]] || return 1
  printf "%s %s %s" "$i" "$lra" "$tp"
}

resolve_path() {
  python3 - "$1" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
}

is_generated_master_name() {
  local name="$1"
  [[ "$name" == *" - Club Master.wav" \
  || "$name" == *" - Club Master (DeHarsh).wav" \
  || "$name" == *" - Streaming Master.wav" \
  || "$name" == *" - Streaming Master (DeHarsh).wav" \
  || "$name" == *" - Clean Master.wav" \
  || "$name" == *" - Clean Master (DeHarsh).wav" ]]
}

render_and_measure() {
  local in_file="$1"
  local tmp_file="$2"
  local lin="$3"
  local lim="$4"
  local os_sr="$5"
  local out_sr="$6"

  ffmpeg -y -hide_banner -loglevel error -i "$in_file" \
    -filter_complex "${PRE_CHAIN},\
aresample=${os_sr}${RESAMPLE_OPT},\
alimiter=level_in=${lin}:level_out=1:limit=${lim}:attack=3:release=45:asc=true:asc_level=0.5:level=false:latency=true,\
aresample=${out_sr}${RESAMPLE_OPT}[out]" \
    -map "[out]" -c:a pcm_s24le -ar "$out_sr" "$tmp_file" || return 1

  [[ -s "$tmp_file" ]] || return 1

  ffmpeg -hide_banner -nostats -i "$tmp_file" -af "ebur128=peak=true:framelog=quiet" -f null - 2>&1 || return 1
}

[[ -n "$OUT_DIR" ]] && mkdir -p "$OUT_DIR"

MODE_LABEL="${PRESET}"
[[ "$DEHARSH" -eq 1 ]] && MODE_LABEL="${MODE_LABEL} + deharsh"

IS_BATCH=0
[[ ${#INPUTS[@]} -gt 1 ]] && IS_BATCH=1
declare -A SEEN_OUTPUTS=()

for INPUT in "${INPUTS[@]}"; do
  [[ -f "$INPUT" ]] || die "File not found: $INPUT"

  BASE="$(basename "$INPUT")"
  if [[ "$IS_BATCH" -eq 1 && "$ANALYZE_ONLY" -eq 0 ]] && is_generated_master_name "$BASE"; then
    echo "Skipping already mastered file: $INPUT"
    continue
  fi

  SRC_SR="$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of default=nw=1:nk=1 "$INPUT" | head -n 1 || true)"
  [[ -z "$SRC_SR" || ! "$SRC_SR" =~ ^[0-9]+$ ]] && SRC_SR="48000"
  OUT_SR="${CUSTOM_SR:-$SRC_SR}"
  OS_SR=$(( OUT_SR * 4 ))

  echo "============================================================"
  echo "Input:   $INPUT (${SRC_SR} Hz)"

  RAW_LOG="$(ffmpeg -hide_banner -nostats -i "$INPUT" -af "ebur128=peak=true:framelog=quiet" -f null - 2>&1)" \
    || die "Failed to analyze input audio: $INPUT"
  RAW_STATS="$(parse_ebur128 "$RAW_LOG")" || die "Failed to parse EBU R128 stats for $INPUT"
  read -r RAW_I RAW_LRA RAW_TP <<< "$RAW_STATS"
  echo "Raw:     ${RAW_I} LUFS | LRA ${RAW_LRA} LU | True Peak ${RAW_TP} dBTP"

  if [[ "$ANALYZE_ONLY" -eq 1 ]]; then
    continue
  fi

  IN_DIR="$(dirname "$INPUT")"
  STEM="${BASE%.*}"
  SUFFIX="Club Master"
  [[ "$PRESET" == "streaming" ]] && SUFFIX="Streaming Master"
  [[ "$PRESET" == "clean" ]] && SUFFIX="Clean Master"
  [[ "$DEHARSH" -eq 1 ]] && SUFFIX="${SUFFIX} (DeHarsh)"

  if [[ -n "$CUSTOM_OUT" ]]; then
    OUTPUT="$CUSTOM_OUT"
  elif [[ -n "$OUT_DIR" ]]; then
    OUTPUT="${OUT_DIR}/${STEM} - ${SUFFIX}.wav"
  else
    OUTPUT="${IN_DIR}/${STEM} - ${SUFFIX}.wav"
  fi

  OUT_PARENT="$(dirname "$OUTPUT")"
  mkdir -p "$OUT_PARENT"

  REAL_IN="$(resolve_path "$INPUT")" || die "Failed to resolve path: $INPUT"
  REAL_OUT="$(resolve_path "$OUTPUT")" || die "Failed to resolve path: $OUTPUT"

  if [[ "$REAL_IN" == "$REAL_OUT" ]]; then
    die "Output path resolves to the same file as input ($INPUT). Refusing to overwrite source audio."
  fi

  if [[ -n "${SEEN_OUTPUTS[$REAL_OUT]+x}" ]]; then
    warn "Output filename collision: '$OUTPUT' was already generated from '${SEEN_OUTPUTS[$REAL_OUT]}'. Skipping '$INPUT' to avoid overwriting."
    continue
  fi
  SEEN_OUTPUTS["$REAL_OUT"]="$INPUT"

  echo "Mode:    ${MODE_LABEL} | Target: ${TARGET_LUFS} LUFS | Ceiling: ${CEILING_DB} dB | 4x OS (${OS_SR} -> ${OUT_SR} Hz, ${RESAMPLER_NAME})"
  echo "Pass 1:  Measuring pre-limiter level..."

  PASS1_LOG="$(ffmpeg -hide_banner -nostats -i "$INPUT" \
    -filter_complex "${PRE_CHAIN},ebur128=peak=true:framelog=quiet" \
    -f null - 2>&1)" || die "Pass 1 measurement failed for $INPUT"
  PRE_STATS="$(parse_ebur128 "$PASS1_LOG")" || die "Failed to parse pre-limiter EBU R128 stats for $INPUT"
  read -r PRE_I _ PRE_TP <<< "$PRE_STATS"

  GAIN_CALC="$(python3 - "$PRE_I" "$PRE_TP" "$TARGET_LUFS" "$CEILING_DB" <<'PY'
import sys
pre_i = float(sys.argv[1])
pre_tp = float(sys.argv[2])
target = float(sys.argv[3])
ceiling = float(sys.argv[4])
delta = target - pre_i
proj_tp = pre_tp + delta
overshoot = max(0.0, proj_tp - ceiling)
raw_gain = delta + 0.22 * overshoot
clamped = 1 if (raw_gain < -6.0 or raw_gain > 14.0) else 0
gain_db = max(-6.0, min(14.0, raw_gain))
print(f"{gain_db:.2f} {10.0 ** (gain_db / 20.0):.4f} {clamped}")
PY
)" || die "Gain calculation failed for $INPUT"
  read -r GAIN_DB LEVEL_IN CLAMPED <<< "$GAIN_CALC"

  if [[ "$CLAMPED" -eq 1 ]]; then
    warn "Calculated gain hit safety clamp (${GAIN_DB} dB). Very quiet or loud source may miss target LUFS."
  fi

  TMP_OUT="$(mktemp "${OUT_PARENT}/.suno-club-master.XXXXXX.wav")"
  EFF_CEILING_DB="$CEILING_DB"
  EFF_LIMIT_LIN="$LIMIT_LIN"

  echo "Pass 2:  Rendering 24-bit/${OUT_SR}Hz master (gain: ${GAIN_DB} dB | level_in=${LEVEL_IN})..."
  OUT_LOG="$(render_and_measure "$INPUT" "$TMP_OUT" "$LEVEL_IN" "$EFF_LIMIT_LIN" "$OS_SR" "$OUT_SR")" \
    || die "Pass 2 render failed for $INPUT"
  OUT_STATS="$(parse_ebur128 "$OUT_LOG")" || die "Failed to parse output EBU R128 stats for $INPUT"
  read -r OUT_I OUT_LRA OUT_TP <<< "$OUT_STATS"

  # Refine loudness once if outside +-0.25 LUFS tolerance
  REFINE_CALC="$(python3 - "$OUT_I" "$TARGET_LUFS" "$GAIN_DB" <<'PY'
import sys
out_i = float(sys.argv[1])
target = float(sys.argv[2])
gain_db = float(sys.argv[3])
err = target - out_i
if abs(err) > 0.25:
    raw_new = gain_db + err * 1.15
    clamped = 1 if (raw_new < -6.0 or raw_new > 14.0) else 0
    new_gain = max(-6.0, min(14.0, raw_new))
    if abs(new_gain - gain_db) < 0.05:
        print("0 0 0 0")
    else:
        print(f"1 {new_gain:.2f} {10.0 ** (new_gain / 20.0):.4f} {clamped}")
else:
    print("0 0 0 0")
PY
)" || die "Refinement calculation failed for $INPUT"
  read -r NEED_REFINE NEW_GAIN NEW_LIN REFINE_CLAMPED <<< "$REFINE_CALC"

  if [[ "$NEED_REFINE" -eq 1 ]]; then
    if [[ "$REFINE_CLAMPED" -eq 1 ]]; then
      warn "Refined gain hit safety clamp (${NEW_GAIN} dB)."
    fi
    GAIN_DB="$NEW_GAIN"
    LEVEL_IN="$NEW_LIN"
    echo "Refine:  First pass hit ${OUT_I} LUFS -> adjusting gain to ${GAIN_DB} dB..."
    OUT_LOG="$(render_and_measure "$INPUT" "$TMP_OUT" "$LEVEL_IN" "$EFF_LIMIT_LIN" "$OS_SR" "$OUT_SR")" \
      || die "Refinement render failed for $INPUT"
    OUT_STATS="$(parse_ebur128 "$OUT_LOG")" || die "Failed to parse refined EBU R128 stats for $INPUT"
    read -r OUT_I OUT_LRA OUT_TP <<< "$OUT_STATS"
  fi

  # Single-pass True-Peak guardrail (re-renders at most once, then warns)
  TP_CALC="$(python3 - "$OUT_TP" "$EFF_CEILING_DB" "$CEILING_SET" <<'PY'
import sys
out_tp = float(sys.argv[1])
ceil_db = float(sys.argv[2])
ceil_set = int(sys.argv[3])
max_allowed = -1.0 if (ceil_set == 0 or ceil_db <= -1.0) else (ceil_db + 0.1)
if out_tp > max_allowed:
    backoff = (out_tp - max_allowed) + 0.15
    new_ceil = max(-6.0, ceil_db - backoff)
    print(f"1 {new_ceil:.2f} {10.0 ** (new_ceil / 20.0):.5f}")
else:
    print("0 0 0")
PY
)" || die "True-Peak check failed for $INPUT"
  read -r TP_ACTION NEW_CEIL NEW_LIM <<< "$TP_CALC"

  if [[ "$TP_ACTION" -eq 1 ]]; then
    echo "TP-Fix:  True Peak hit ${OUT_TP} dBTP -> lowering ceiling to ${NEW_CEIL} dB and re-rendering..."
    EFF_CEILING_DB="$NEW_CEIL"
    EFF_LIMIT_LIN="$NEW_LIM"
    OUT_LOG="$(render_and_measure "$INPUT" "$TMP_OUT" "$LEVEL_IN" "$EFF_LIMIT_LIN" "$OS_SR" "$OUT_SR")" \
      || die "True-Peak re-render failed for $INPUT"
    OUT_STATS="$(parse_ebur128 "$OUT_LOG")" || die "Failed to parse True-Peak re-render stats for $INPUT"
    read -r OUT_I OUT_LRA OUT_TP <<< "$OUT_STATS"

    if python3 - "$OUT_TP" "$CEILING_DB" "$CEILING_SET" <<'PY'
import sys
out_tp = float(sys.argv[1])
ceil_db = float(sys.argv[2])
ceil_set = int(sys.argv[3])
max_allowed = -1.0 if (ceil_set == 0 or ceil_db <= -1.0) else (ceil_db + 0.1)
sys.exit(0 if out_tp > max_allowed else 1)
PY
    then
      warn "Final True Peak (${OUT_TP} dBTP) still exceeds ceiling tolerance. Consider lowering --ceiling."
    fi
  fi

  chmod 0644 "$TMP_OUT" 2>/dev/null || true
  mv -f "$TMP_OUT" "$OUTPUT"
  TMP_OUT=""

  echo "Master:  ${OUT_I} LUFS | LRA ${OUT_LRA} LU | True Peak ${OUT_TP} dBTP"
  echo "Saved:   $OUTPUT"
done

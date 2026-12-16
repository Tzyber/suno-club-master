#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

VERSION="0.1.0"
PRESET="club"
TARGET_LUFS=""
CEILING_DB="-1.2"
DEHARSH=0
ANALYZE_ONLY=0
CUSTOM_OUT=""
OUT_DIR=""
INPUTS=()

usage() {
  cat <<EOF
suno-club-master v${VERSION} — Transparent FFmpeg Club Mastering CLI for AI Audio (Suno, Udio, etc.)

Usage:
  $(basename "$0") [options] <input1.wav> [input2.wav ...]

Options:
  --preset <name>    Mastering preset: club (default), streaming, clean
                       club:      -9.2 LUFS | Club EQ + M/S Mono Sub + Air Lift
                       streaming: -11.0 LUFS | Club EQ + M/S Mono Sub + More Headroom
                       clean:     -10.0 LUFS | 24 Hz HPF + 140 Hz Mono Sub Lock only
  --deharsh          Reduce AI high-end shimmer (-1.8 dB @ 8.2 kHz) and soften side shelf
  --target <LUFS>    Override integrated loudness target (e.g. -8.5, -9.2, -14.0)
  --ceiling <dB>     Oversampled limiter ceiling in dB (default: -1.2, keeps True Peak <= -1.0 dBTP)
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

check_deps() {
  command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg is required but not installed."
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

[[ ${#INPUTS[@]} -eq 0 ]] && { usage; exit 1; }
[[ -n "$CUSTOM_OUT" && ${#INPUTS[@]} -gt 1 ]] && die "--out can only be used with a single input file (use --out-dir for batch mode)."

check_deps

# Resolve preset defaults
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

# Validate numeric parameters and compute linear limiter ceiling
LIMIT_LIN="$(python3 - "$TARGET_LUFS" "$CEILING_DB" <<'PY'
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
print(f"{10.0 ** (ceiling / 20.0):.5f}")
PY
)"

# Detect soxr availability for oversampling
if ffmpeg -hide_banner -filters 2>/dev/null | grep -q "aresample" && ffmpeg -hide_banner -buildconf 2>/dev/null | grep -q -- "--enable-libsoxr"; then
  RESAMPLE_OPT=":resampler=soxr"
else
  RESAMPLE_OPT=""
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
  i="$(printf "%s\n" "$log" | awk '/Integrated loudness:/{f=1} f && /I:/{print $2; exit}')"
  lra="$(printf "%s\n" "$log" | awk '/Loudness range:/{f=1} f && /LRA:/{print $2; exit}')"
  tp="$(printf "%s\n" "$log" | awk '/True peak:/{f=1} f && /Peak:/{print $2; exit}')"
  printf "%s %s %s" "$i" "$lra" "$tp"
}

render_and_measure() {
  local in_file="$1"
  local out_file="$2"
  local lin="$3"

  ffmpeg -y -hide_banner -loglevel error -i "$in_file" \
    -filter_complex "${PRE_CHAIN},\
aresample=192000${RESAMPLE_OPT},\
alimiter=level_in=${lin}:level_out=1:limit=${LIMIT_LIN}:attack=3:release=45:asc=true:asc_level=0.5:level=false:latency=true,\
aresample=48000${RESAMPLE_OPT}[out]" \
    -map "[out]" -c:a pcm_s24le -ar 48000 "$out_file"

  ffmpeg -hide_banner -nostats -i "$out_file" -af "ebur128=peak=true" -f null - 2>&1
}

[[ -n "$OUT_DIR" ]] && mkdir -p "$OUT_DIR"

MODE_LABEL="${PRESET}"
[[ "$DEHARSH" -eq 1 ]] && MODE_LABEL="${MODE_LABEL} + deharsh"

for INPUT in "${INPUTS[@]}"; do
  [[ -f "$INPUT" ]] || die "File not found: $INPUT"

  echo "============================================================"
  echo "Input:   $INPUT"

  RAW_LOG="$(ffmpeg -hide_banner -nostats -i "$INPUT" -af "ebur128=peak=true" -f null - 2>&1)"
  read -r RAW_I RAW_LRA RAW_TP <<< "$(parse_ebur128 "$RAW_LOG")"
  echo "Raw:     ${RAW_I} LUFS | LRA ${RAW_LRA} LU | True Peak ${RAW_TP} dBTP"

  if [[ "$ANALYZE_ONLY" -eq 1 ]]; then
    continue
  fi

  IN_DIR="$(dirname "$INPUT")"
  BASE="$(basename "$INPUT")"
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

  echo "Mode:    ${MODE_LABEL} | Target: ${TARGET_LUFS} LUFS | Ceiling: ${CEILING_DB} dB"
  echo "Pass 1:  Measuring pre-limiter level..."

  PASS1_LOG="$(ffmpeg -hide_banner -nostats -i "$INPUT" \
    -filter_complex "${PRE_CHAIN},ebur128=peak=true" \
    -f null - 2>&1)"
  read -r PRE_I _ PRE_TP <<< "$(parse_ebur128 "$PASS1_LOG")"
  [[ -z "$PRE_I" || -z "$PRE_TP" ]] && die "Failed to measure EBU R128 stats for $INPUT"

  read -r GAIN_DB LEVEL_IN <<< "$(python3 - "$PRE_I" "$PRE_TP" "$TARGET_LUFS" "$CEILING_DB" <<'PY'
import sys
pre_i = float(sys.argv[1])
pre_tp = float(sys.argv[2])
target = float(sys.argv[3])
ceiling = float(sys.argv[4])
delta = target - pre_i
proj_tp = pre_tp + delta
overshoot = max(0.0, proj_tp - ceiling)
gain_db = max(-6.0, min(14.0, delta + 0.22 * overshoot))
print(f"{gain_db:.2f} {10.0 ** (gain_db / 20.0):.4f}")
PY
)"

  echo "Pass 2:  Rendering 24-bit/48kHz master (gain: ${GAIN_DB} dB | level_in=${LEVEL_IN})..."
  OUT_LOG="$(render_and_measure "$INPUT" "$OUTPUT" "$LEVEL_IN")"
  read -r OUT_I OUT_LRA OUT_TP <<< "$(parse_ebur128 "$OUT_LOG")"

  read -r NEED_REFINE NEW_GAIN NEW_LIN <<< "$(python3 - "$OUT_I" "$TARGET_LUFS" "$GAIN_DB" <<'PY'
import sys
out_i = float(sys.argv[1])
target = float(sys.argv[2])
gain_db = float(sys.argv[3])
err = target - out_i
if abs(err) > 0.25:
    new_gain = max(-6.0, min(14.0, gain_db + err * 1.15))
    print(f"1 {new_gain:.2f} {10.0 ** (new_gain / 20.0):.4f}")
else:
    print("0 0 0")
PY
)"

  if [[ "$NEED_REFINE" -eq 1 ]]; then
    echo "Refine:  First pass hit ${OUT_I} LUFS -> adjusting gain to ${NEW_GAIN} dB..."
    OUT_LOG="$(render_and_measure "$INPUT" "$OUTPUT" "$NEW_LIN")"
    read -r OUT_I OUT_LRA OUT_TP <<< "$(parse_ebur128 "$OUT_LOG")"
  fi

  echo "Master:  ${OUT_I} LUFS | LRA ${OUT_LRA} LU | True Peak ${OUT_TP} dBTP"
  echo "Saved:   $OUTPUT"
done

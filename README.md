# suno-club-master

A lightweight, cross-platform Python + FFmpeg club mastering CLI built for AI-generated tracks (Suno, Udio, etc.). Runs identically on **Windows, macOS, and Linux** with zero third-party Python packages, no DAW plugins, and no cloud subscriptions.

## Why?

AI music exports (like Suno WAVs) often come out around `-15 LUFS` with boxed low-mids (`~240 Hz`), narrow high-end stereo width, and unused peak headroom. Meanwhile, built-in AI "Remaster" tools re-synthesize the audio and often soften transients or make drops sound muffled.

`suno-club-master` applies pure, transparent DSP mastering locally without re-generating a single sample:
- **Cross-platform single-file CLI** (Python 3.10+ standard library only, works natively in Windows PowerShell/CMD, macOS Terminal, and Linux)
- **64-bit float internal precision** (`dblp`) rendered out to **24-bit WAV** at the track's **native sample rate** (preserves `44.1 kHz` or `48 kHz` automatically, or override with `--sr`)
- **Surgical AI-audio tonal polish** (24 Hz subsonic cleanup, 82 Hz kick punch, 240 Hz mud reduction, controlled air lift)
- **Mid/Side matrix with low-frequency side attenuation (140 Hz 2-pole HPF)** (tightens sub-bass `< 140 Hz` to near-mono while gently widening highs above 3 kHz)
- **True 4x oversampled limiting** (`4 * sample_rate` via `soxr`, with automatic `swr` fallback -> lookahead `alimiter` with adaptive release -> downsample back to native rate) plus a single-pass **True-Peak guardrail** targeting `<= -1.0 dBTP` (re-renders once with a tighter ceiling and slight loudness compensation if downsampling ringing exceeds the limit, then warns if True Peak or loudness still drifts)
- **Auto-Two-Pass loudness targeting** (automatically measures each track and converges onto your target LUFS without over-driving the limiter)
- **Optional `--deharsh` mode** to tame metallic AI hi-hat shimmer (`7-10 kHz`)
- **Safe batch & file handling** (atomic temp-file writes, cleanup on `Ctrl+C`, same-file protection, explicit `--force` / `-f` required to overwrite existing masters, automatic skipping of already-mastered files in batch mode, and duplicate filename collision protection)

---

## Signal Chain

```text
Input WAV (e.g. 44.1 kHz or 48 kHz)
  └─► 64-bit Float (dblp)
        └─► 24 Hz High-Pass (subsonic cleanup)
              └─► Surgical EQ (+0.9 dB @ 82 Hz | -1.3 dB @ 240 Hz | +0.6 dB @ 3.2 kHz | +1.2 dB shelf @ 8.5 kHz)
                    └─► Mid/Side Matrix
                          ├─► Mid:  untouched (vocals & kick stay dead-center)
                          └─► Side: 140 Hz 2-pole High-Pass (near-mono sub) + High-Shelf (+2.0 dB @ 3 kHz)
                                └─► 4x Oversampling (e.g. 176.4 kHz or 192 kHz via soxr/swr)
                                      └─► Auto-Calibrated Lookahead Limiter (asc=true, ceiling -1.2 dB)
                                            └─► Downsample to native sample rate / 24-bit PCM WAV
                                                  └─► EBU R128 + True-Peak Check (targets <= -1.0 dBTP)
```

---

## Requirements

- **Python 3.10+** (standard library only, no `pip` dependencies)
- **FFmpeg** (`ffmpeg` and `ffprobe` in `PATH`; `libsoxr` recommended, falls back to `swr` automatically):
  - **Windows:** `winget install Gyan.FFmpeg`
  - **macOS:** `brew install ffmpeg`
  - **Linux:** `sudo apt install ffmpeg` (or `sudo pacman -S ffmpeg`)

---

## Installation & Quick Start

### Option 1: Run directly (no install required)

```bash
python suno_club_master.py track.wav
```

### Option 2: Install as a global CLI command (Windows / macOS / Linux)

```bash
# Using pipx (recommended) or uv / pip
pipx install .
# or: pip install .

# Then run from anywhere:
suno-club-master track.wav
```

### Common Examples

```bash
# Standard club master (-9.2 LUFS target, targets <= -1.0 dBTP)
suno-club-master track.wav

# Overwrite an existing master file
suno-club-master track.wav --force

# Tame metallic AI hi-hat shimmer / harsh highs
suno-club-master track.wav --deharsh

# More dynamic streaming preset (-11.0 LUFS)
suno-club-master track.wav --preset streaming

# Clean minimal pass (no tonal EQ, 140 Hz side HPF + transparent limiting only)
suno-club-master track.wav --preset clean

# Custom loudness target or sample rate
suno-club-master track.wav --target -8.5 --sr 48000

# Batch master an entire folder (wildcards work on Windows CMD/PowerShell too)
suno-club-master "./exports/*.wav" --out-dir ./mastered

# Inspect LUFS / LRA / True Peak without rendering
suno-club-master --analyze-only track.wav
```

---

## Presets

| Preset | Default Target | Processing |
| :--- | :---: | :--- |
| `club` *(default)* | `-9.2 LUFS` | Subsonic HPF, Club EQ, M/S Near-Mono Sub (`< 140 Hz` side HPF), Side Air Lift, 4x Oversampled Limiting |
| `streaming` | `-11.0 LUFS` | Same tonal & M/S chain as `club`, gentler limiting for higher dynamic range |
| `clean` | `-10.0 LUFS` | 24 Hz HPF + 140 Hz Side HPF + 4x Oversampled Limiting (no tonal EQ) |

Add `--deharsh` to any preset to apply a surgical `-1.8 dB @ 8.2 kHz` shimmer cut (and soften high-end shelving on `club` and `streaming`).

---

## Example Result (Bass House / Brazilian Bass WAV)

| Metric | Raw Export | `club` Master |
| :--- | :---: | :--- |
| **Integrated Loudness** | `-15.1 LUFS` | **`-9.3 LUFS`** |
| **Loudness Range (LRA)** | `5.6 LU` | **`4.4 LU`** |
| **True Peak** | `-3.8 dBTP` | **`-1.2 dBTP`** (`0` clipped samples) |
| **Sub (`20-60 Hz`) Side/Mid** | `-27.1 dB` | **`-45.7 dB`** (near-mono sub) |

---

## Running Tests

```bash
python -m unittest discover -s tests -v
```

---

## License

MIT. See [LICENSE](LICENSE).

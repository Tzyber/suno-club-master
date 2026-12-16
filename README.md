# suno-club-master

A lightweight Bash + FFmpeg club mastering CLI built for AI-generated tracks (Suno, Udio, etc.). No DAW plugins, no cloud subscriptions, no `pip` packages.

## Why?

AI music exports (like Suno WAVs) often come out around `-15 LUFS` with boxed low-mids (`~240 Hz`), narrow high-end stereo width, and unused peak headroom. Meanwhile, built-in AI "Remaster" tools re-synthesize the audio and often soften transients or make drops sound muffled.

`suno-club-master` applies pure, transparent DSP mastering locally without re-generating a single sample:
- **64-bit float internal precision** (`dblp`) rendered out to **24-bit / 48 kHz WAV**
- **Surgical AI-audio tonal polish** (24 Hz subsonic cleanup, 82 Hz kick punch, 240 Hz mud reduction, controlled air lift)
- **Phase-coherent Mid/Side matrix** that locks sub-bass `< 140 Hz` strictly mono while opening up high-frequency stereo width
- **4x oversampled True-Peak limiting** (`192 kHz` via `soxr` → `alimiter` with adaptive release → `48 kHz`) with `-1.2 dB` ceiling to catch inter-sample peaks and downsampling ringing (`<= -1.0 dBTP`)
- **Auto-Two-Pass loudness targeting** (automatically measures each track and hits your target LUFS cleanly without over-driving the limiter)
- **Optional `--deharsh` mode** to tame metallic AI hi-hat shimmer (`7–10 kHz`)

---

## Signal Chain

```text
Input WAV
  └─► 64-bit Float (dblp)
        └─► 24 Hz High-Pass (subsonic cleanup)
              └─► Surgical EQ (+0.9 dB @ 82 Hz | -1.3 dB @ 240 Hz | +0.6 dB @ 3.2 kHz | +1.2 dB shelf @ 8.5 kHz)
                    └─► Mid/Side Matrix
                          ├─► Mid:  untouched (vocals & kick stay dead-center)
                          └─► Side: 140 Hz High-Pass (mono sub lock) + High-Shelf (+2.0 dB @ 3 kHz)
                                └─► 4x Oversampling (192 kHz soxr)
                                      └─► Auto-Calibrated Lookahead Limiter (asc=true, ceiling -1.2 dB)
                                            └─► Downsample to 48 kHz / 24-bit PCM WAV
                                                  └─► EBU R128 Verification
```

---

## Requirements

- `bash`
- `ffmpeg` (with `libsoxr` recommended; falls back cleanly if unavailable)
- `python3` (standard library only, no `pip` packages required)

---

## Quick Start

```bash
chmod +x suno-club-master.sh

# Standard club master (-9.2 LUFS target, <= -1.0 dBTP)
./suno-club-master.sh track.wav

# Tame metallic AI hi-hat shimmer / harsh highs
./suno-club-master.sh track.wav --deharsh

# More dynamic streaming preset (-11.0 LUFS)
./suno-club-master.sh track.wav --preset streaming

# Clean minimal pass (no tonal EQ, mono sub lock + transparent limiting only)
./suno-club-master.sh track.wav --preset clean

# Custom loudness target
./suno-club-master.sh track.wav --target -8.5

# Batch master an entire folder
./suno-club-master.sh ./exports/*.wav --out-dir ./mastered

# Inspect LUFS / LRA / True Peak without rendering
./suno-club-master.sh --analyze-only track.wav
```

---

## Presets

| Preset | Default Target | Processing |
| :--- | :---: | :--- |
| `club` *(default)* | `-9.2 LUFS` | Subsonic HPF, Club EQ, M/S Mono Sub Lock (`< 140 Hz`), Side Air Lift, 4x Oversampled Limiting |
| `streaming` | `-11.0 LUFS` | Same tonal & M/S chain as `club`, gentler limiting for higher dynamic range |
| `clean` | `-10.0 LUFS` | 24 Hz HPF + 140 Hz Mono Sub Lock + 4x Oversampled Limiting (no tonal EQ) |

Add `--deharsh` to any preset to apply a surgical `-1.8 dB @ 8.2 kHz` shimmer cut (and soften high-end shelving on `club` and `streaming`).

---

## Example Result (Bass House / Brazilian Bass WAV)

| Metric | Raw Export | `club` Master |
| :--- | :---: | :---: |
| **Integrated Loudness** | `-15.1 LUFS` | **`-9.3 LUFS`** |
| **Loudness Range (LRA)** | `5.6 LU` | **`4.4 LU`** |
| **True Peak** | `-3.8 dBTP` | **`-1.2 dBTP`** (`0` clipped samples) |
| **Sub (`20–60 Hz`) Side/Mid** | `-27.1 dB` | **`-45.7 dB`** (rock-solid mono) |

---

## License

MIT. See [LICENSE](LICENSE).

"""Unit and integration tests for suno_club_master (standard library unittest only)."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import suno_club_master as scm


SAMPLE_EBUR128 = """
[Parsed_ebur128_0 @ 0x1234] Summary:

  Integrated loudness:
    I:         -15.1 LUFS
    Threshold: -25.1 LUFS

  Loudness range:
    LRA:         5.6 LU
    Threshold: -35.1 LUFS
    LRA low:   -18.2 LUFS
    LRA high:  -12.6 LUFS

  True peak:
    Peak:       -3.8 dBFS
"""


class TestParsingAndHelpers(unittest.TestCase):
    def test_parse_ebur128_valid(self) -> None:
        stats = scm.parse_ebur128(SAMPLE_EBUR128)
        self.assertAlmostEqual(stats.integrated, -15.1)
        self.assertAlmostEqual(stats.lra, 5.6)
        self.assertAlmostEqual(stats.true_peak, -3.8)

    def test_parse_ebur128_uses_last_summary(self) -> None:
        older = SAMPLE_EBUR128.replace("-15.1", "-20.0").replace("-3.8", "-9.0")
        stats = scm.parse_ebur128(older + "\n" + SAMPLE_EBUR128)
        self.assertAlmostEqual(stats.integrated, -15.1)
        self.assertAlmostEqual(stats.true_peak, -3.8)

    def test_parse_ebur128_rejects_silent_or_invalid(self) -> None:
        silent = """
        Summary:
          Integrated loudness:
            I:         -70.0 LUFS
          Loudness range:
            LRA:         0.0 LU
          True peak:
            Peak:       -inf dBFS
        """
        with self.assertRaises(RuntimeError):
            scm.parse_ebur128(silent)
        with self.assertRaises(RuntimeError):
            scm.parse_ebur128("no summary here")

    def test_is_generated_master_name(self) -> None:
        self.assertTrue(scm.is_generated_master_name("Track - Club Master.wav"))
        self.assertTrue(scm.is_generated_master_name("Track - Club Master (DeHarsh).WAV"))
        self.assertTrue(scm.is_generated_master_name("Track - Streaming Master.wav"))
        self.assertTrue(scm.is_generated_master_name("Track - Clean Master (DeHarsh).wav"))
        self.assertFalse(scm.is_generated_master_name("Track.wav"))
        self.assertFalse(scm.is_generated_master_name("My Masterpiece.wav"))

    def test_expand_inputs_glob_and_ignores_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a.wav").write_bytes(b"1")
            (root / "b.wav").write_bytes(b"2")
            (root / "dir.wav").mkdir()

            result = scm.expand_inputs([str(root / "*.wav")])
            names = [p.name for p in result]
            self.assertEqual(names, ["a.wav", "b.wav"])

            missing = scm.expand_inputs([str(root / "*.flac")])
            self.assertEqual(missing, [root / "*.flac"])

    def test_parse_args_ceiling_explicit_flag(self) -> None:
        a1 = scm.parse_args(["track.wav"])
        self.assertFalse(a1.ceiling_explicit)
        self.assertAlmostEqual(a1.ceiling, -1.2)
        self.assertFalse(a1.force)

        a2 = scm.parse_args(["track.wav", "--ceiling", "-1.2", "-f"])
        self.assertTrue(a2.ceiling_explicit)
        self.assertAlmostEqual(a2.ceiling, -1.2)
        self.assertTrue(a2.force)


class TestFilterChain(unittest.TestCase):
    def test_club_chain_upmixes_stereo_and_has_shelves(self) -> None:
        chain = scm.build_pre_chain("club", deharsh=False)
        self.assertIn("channel_layouts=stereo", chain)
        self.assertIn("highpass=f=140:poles=2", chain)
        self.assertIn("highshelf=f=8500:t=q:w=0.7:g=1.2", chain)
        self.assertIn("highshelf=f=3000:t=q:w=0.7:g=2.0", chain)
        self.assertNotIn("equalizer=f=8200", chain)

    def test_clean_plus_deharsh_has_no_shelves(self) -> None:
        chain = scm.build_pre_chain("clean", deharsh=True)
        self.assertIn("equalizer=f=8200:t=q:w=2.2:g=-1.8", chain)
        self.assertIn("highpass=f=140:poles=2", chain)
        self.assertNotIn("highshelf", chain)
        self.assertNotIn("equalizer=f=82:", chain)

    def test_club_plus_deharsh_softens_side_shelf(self) -> None:
        chain = scm.build_pre_chain("club", deharsh=True)
        self.assertIn("equalizer=f=8200:t=q:w=2.2:g=-1.8", chain)
        self.assertIn("highshelf=f=3500:t=q:w=0.7:g=1.2", chain)


class TestFileGuardsAndTPFix(unittest.TestCase):
    def test_same_file_and_existing_output_protection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "song.wav"
            src.write_bytes(b"fake")
            existing = root / "song - Club Master.wav"
            existing.write_bytes(b"existing")

            fake_stats = scm.LoudnessStats(-15.0, 5.0, -3.5)
            with mock.patch.object(scm, "probe_sample_rate", return_value=48000), \
                 mock.patch.object(scm, "measure_audio", return_value=fake_stats):
                # Same-file overwrite refused
                with self.assertRaisesRegex(RuntimeError, "Refusing to overwrite source"):
                    scm.process_track(
                        src,
                        preset="club",
                        deharsh=False,
                        target_lufs=-9.2,
                        ceiling_db=-1.2,
                        ceiling_explicit=False,
                        custom_sr=None,
                        custom_out=str(src),
                        out_dir=None,
                        force=True,
                        analyze_only=False,
                        is_batch=False,
                        pre_chain="pre",
                        resample_opt=":resampler=soxr",
                        resampler_name="soxr",
                        seen_outputs={},
                    )

                # Existing output refused without --force
                with self.assertRaisesRegex(RuntimeError, "already exists"):
                    scm.process_track(
                        src,
                        preset="club",
                        deharsh=False,
                        target_lufs=-9.2,
                        ceiling_db=-1.2,
                        ceiling_explicit=False,
                        custom_sr=None,
                        custom_out=None,
                        out_dir=None,
                        force=False,
                        analyze_only=False,
                        is_batch=False,
                        pre_chain="pre",
                        resample_opt=":resampler=soxr",
                        resampler_name="soxr",
                        seen_outputs={},
                    )

    def test_batch_collision_skips_second_duplicate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            d1, d2, out = root / "d1", root / "d2", root / "out"
            d1.mkdir(); d2.mkdir(); out.mkdir()
            f1 = d1 / "dup.wav"
            f2 = d2 / "dup.wav"
            f1.write_bytes(b"1"); f2.write_bytes(b"2")

            fake_stats = scm.LoudnessStats(-15.0, 5.0, -3.5)
            existing_out = out / "dup - Club Master.wav"
            existing_out.write_bytes(b"already-written-by-f1")
            seen = {scm.normalize_key(existing_out): f1}

            with mock.patch.object(scm, "probe_sample_rate", return_value=48000), \
                 mock.patch.object(scm, "measure_audio", return_value=fake_stats), \
                 mock.patch.object(scm, "render_and_measure") as mock_render:
                # Must skip cleanly as collision even when existing_out exists and force=False
                scm.process_track(
                    f2,
                    preset="club",
                    deharsh=False,
                    target_lufs=-9.2,
                    ceiling_db=-1.2,
                    ceiling_explicit=False,
                    custom_sr=None,
                    custom_out=None,
                    out_dir=str(out),
                    force=False,
                    analyze_only=False,
                    is_batch=True,
                    pre_chain="pre",
                    resample_opt=":resampler=soxr",
                    resampler_name="soxr",
                    seen_outputs=seen,
                )
                mock_render.assert_not_called()

    def test_tp_guardrail_re_renders_once_with_gain_compensation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "hot.wav"
            src.write_bytes(b"fake")

            raw = scm.LoudnessStats(-15.0, 5.0, -3.0)
            hot_pass = scm.LoudnessStats(-9.2, 4.5, -0.7)   # Exceeds -1.0 dBTP
            fixed_pass = scm.LoudnessStats(-9.2, 4.5, -1.1) # Fixed cleanly

            calls: list[tuple[float, float]] = []

            def fake_render(_in, tmp_path, _pre, _rs, level_in, limit_lin, _os, _sr):
                calls.append((level_in, limit_lin))
                tmp_path.write_bytes(b"mastered-wav-data")
                return hot_pass if len(calls) == 1 else fixed_pass

            with mock.patch.object(scm, "probe_sample_rate", return_value=48000), \
                 mock.patch.object(scm, "measure_audio", return_value=raw), \
                 mock.patch.object(scm, "render_and_measure", side_effect=fake_render):
                scm.process_track(
                    src,
                    preset="club",
                    deharsh=False,
                    target_lufs=-9.2,
                    ceiling_db=-1.2,
                    ceiling_explicit=False,
                    custom_sr=None,
                    custom_out=None,
                    out_dir=None,
                    force=False,
                    analyze_only=False,
                    is_batch=False,
                    pre_chain="pre",
                    resample_opt=":resampler=soxr",
                    resampler_name="soxr",
                    seen_outputs={},
                )

            self.assertEqual(len(calls), 2)
            # Second call has lower ceiling limit AND slightly compensated higher level_in
            self.assertLess(calls[1][1], calls[0][1])
            self.assertGreater(calls[1][0], calls[0][0])
            self.assertTrue((root / "hot - Club Master.wav").is_file())


@unittest.skipUnless(
    shutil.which("ffmpeg") and shutil.which("ffprobe"),
    "ffmpeg/ffprobe not available",
)
class TestFFmpegIntegration(unittest.TestCase):
    def test_end_to_end_44k_render_and_force(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "synth.wav"
            subprocess.run(
                [
                    "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                    "-f", "lavfi", "-i", "sine=f=60:r=44100:d=2,volume=-12dB",
                    "-f", "lavfi", "-i", "anoisesrc=r=44100:d=2:c=pink,volume=-8dB",
                    "-filter_complex", "[0:a][1:a]amix=inputs=2:normalize=0,pan=stereo|c0=c0|c1=0.9*c0",
                    "-c:a", "pcm_s16le", "-ar", "44100", str(src),
                ],
                check=True,
            )

            rc = scm.main([str(src)])
            self.assertEqual(rc, 0)
            out = root / "synth - Club Master.wav"
            self.assertTrue(out.is_file())
            self.assertEqual(scm.probe_sample_rate(out), 44100)

            # Second run without --force returns exit 1
            self.assertEqual(scm.main([str(src)]), 1)
            # With --force returns exit 0
            self.assertEqual(scm.main([str(src), "--force"]), 0)


if __name__ == "__main__":
    unittest.main()

# SPDX-License-Identifier: GPL-3.0-only
"""Regressions for Universal calibration and the saved Combined Bass profiles."""

from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

import blend
from native_eq import _cascade
from test_tight_kick import eq_matrix


class CombinedBassTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def generate(self, profile, target="Universal", **kwargs):
        flags = ["--universal"] if target == "Universal" else ["--hp", target]
        out = self.root / profile / target
        argv = ["blend.py", "--tight-kick", "--bass-profile", profile,
                *flags, "--compute", "cpu", "--out", str(out)]
        for key, value in kwargs.items():
            argv.extend(["--" + key, str(value)])
        with (patch.object(sys, "argv", argv), redirect_stdout(io.StringIO()),
              patch.object(blend, "index", side_effect=AssertionError("network index used")),
              patch.object(blend, "fetch", side_effect=AssertionError("network fetch used"))):
            blend.main()
        path, = (out / "output").glob("*.json")
        self.assertEqual([p for p in out.rglob("*") if p.is_file()], [path])
        return json.loads(path.read_text())["output"]

    def test_universal_removes_calibration_and_preserves_center_balance(self):
        rate, h = blend.read_ir_wav(blend.DATA / Path(blend.APPLE_CORRECTION).name, "reference")
        measured = blend.tame(blend.mag_db(h[:, 0], rate))
        reference = measured[(blend.F >= 500) & (blend.F <= 2000)].mean()
        inverse = np.clip(reference - measured, -6, 6) * blend.log_window(10, 20, 15000, 21000)
        hz = np.geomspace(30, 15000, 512)
        expected = np.interp(hz, blend.F, inverse)
        for profile, label in (("combined", "Combined Bass"), ("tactile", "Combined Bass Tactile")):
            with self.subTest(profile=profile):
                universal = self.generate(profile)
                airpods = self.generate(profile, "AirPods Max 2")
                source = Path(blend.__file__).parent / "presets" / (
                    f"Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, {label}).json")
                self.assertEqual(airpods, json.loads(source.read_text())["output"])
                self.assertEqual(universal["midside_equalizer#0"], airpods["midside_equalizer#0"])
                self.assertEqual(universal["limiter#0"], airpods["limiter#0"])
                original = eq_matrix(airpods, hz, 48000)
                adapted = eq_matrix(universal, hz, 48000)
                ratios = []
                for signal in ((1, 1), (1, -1)):
                    ratio = (adapted @ signal) / (original @ signal)
                    np.testing.assert_allclose(20 * np.log10(abs(ratio)), expected[:, None] * np.ones((1, 2)),
                                               atol=0.5)
                    ratios.append(ratio)
                # The shared calibration removal must preserve mid/side phase and balance.
                np.testing.assert_allclose(ratios[0], ratios[1], atol=1e-9)
                for graph_rate in blend.GRAPH_RATES:
                    cfg = universal["equalizer#0"]
                    for channel in ("left", "right"):
                        sos = _cascade([cfg[channel][f"band{i}"] for i in range(cfg["num-bands"])],
                                       graph_rate, True)
                        self.assertTrue(all(max(abs(np.roots(section[3:]))) < 1 for section in sos))

    def test_level_adjustment_preserves_bass_bands(self):
        original = self.generate("combined")
        adjusted = self.generate("combined", level=-3)
        self.assertEqual(adjusted["midside_equalizer#0"]["input-gain"],
                         original["midside_equalizer#0"]["input-gain"] - 3)
        for channel in ("mid", "side"):
            self.assertEqual(adjusted["midside_equalizer#0"][channel],
                             original["midside_equalizer#0"][channel])

    def test_unsupported_profile_options_fail_before_writing(self):
        for flags in ([], ["--tight-kick"], ["--tight-kick", "--speakers", "laptop"],
                      ["--tight-kick", "--universal", "--clear-mids"],
                      ["--tight-kick", "--universal", "--ir-rate", "96000"]):
            argv = ["blend.py", "--bass-profile", "combined", "--out", str(self.root), *flags]
            with self.subTest(flags=flags), patch.object(sys, "argv", argv), redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    blend.main()
        self.assertFalse(any(self.root.rglob("*.json")))


if __name__ == "__main__":
    unittest.main()

# SPDX-License-Identifier: GPL-3.0-only
# Copyright (C) 2026 novesce
"""Offline playback and publication regressions for native EasyEffects presets."""

from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

import blend


def eq_response(config, channel, frequencies, rate):
    """Independent RBJ/APO transfer from the JSON controls, ahead of the input trim."""
    h = np.full(len(frequencies), 10 ** (config.get("output-gain", 0.0) / 20), dtype=complex)
    for band in config[channel].values():
        kind = band["type"]
        if kind == "Off":
            continue
        if (band["mode"], band["slope"]) != ("APO (DR)", "x1"):
            raise ValueError(f"unsupported EQ mode {band}")
        s = 1j * np.tan(np.pi * frequencies / rate) / np.tan(np.pi * band["frequency"] / rate)
        q, a = band["q"], 10 ** (band["gain"] / 40)
        if kind == "Bell":
            h *= (s**2 + a * s / q + 1) / (s**2 + s / (a * q) + 1)
        elif kind == "Lo-shelf":
            h *= a * (s**2 + np.sqrt(a) * s / q + a) / (a * s**2 + np.sqrt(a) * s / q + 1)
        elif kind == "Hi-shelf":
            h *= a * (a * s**2 + np.sqrt(a) * s / q + 1) / (s**2 + np.sqrt(a) * s / q + a)
        elif kind == "Hi-pass":
            h *= s**2 / (s**2 + s / q + 1)
        elif kind == "Lo-pass":
            h /= s**2 + s / q + 1
        else:
            raise ValueError(f"unsupported filter type {kind}")
    return h


def eq_matrix(preset, frequencies, rate):
    """Cascade the exported LR and MS controls in physical left/right coordinates."""
    matrix = np.broadcast_to(np.eye(2), (len(frequencies), 2, 2))
    for name in preset["plugins_order"]:
        if not name.startswith(("equalizer#", "midside_equalizer#")) or preset[name]["bypass"]:
            continue
        eq = preset[name]
        stage = np.zeros(matrix.shape, dtype=complex)
        if "mid" in eq:
            mid = eq_response(eq, "mid", frequencies, rate)
            side = eq_response(eq, "side", frequencies, rate)
            stage[:, 0, 0] = stage[:, 1, 1] = (mid + side) / 2
            stage[:, 1, 0] = stage[:, 0, 1] = (mid - side) / 2
        else:
            stage[:, 0, 0] = eq_response(eq, "left", frequencies, rate)
            stage[:, 1, 1] = eq_response(eq, "right", frequencies, rate)
        matrix = (stage @ matrix) * 10 ** (eq["input-gain"] / 20)
    return matrix


def peak_db(preset, hz, rate=48000):
    transfer = eq_matrix(preset, hz, rate)
    return 20 * np.log10(np.maximum(np.max(abs(transfer).sum(axis=2), axis=1), 1e-15))


def bass_excess(preset, rate=48000):
    bass = peak_db(preset, np.geomspace(20, 140, 257), rate)
    mids = peak_db(preset, np.geomspace(400, 1500, 129), rate)
    return bass.max() - np.median(mids)


def transient_bound_db(preset, rate):
    """Reconstruct a full second of IIR response and bound all four intersample phases."""
    frequencies = np.fft.rfftfreq(rate, 1 / rate)
    paths = np.fft.irfft(eq_matrix(preset, frequencies, rate), axis=0)
    bound = np.max(abs(paths).sum(axis=(0, 2)))
    # The symmetric 4x interpolator spans -10..10 source samples.
    # Full convolution keeps the negative-time response of each phase.
    taps = np.sinc(np.arange(-40, 41) / 4) * np.kaiser(81, 12)
    taps *= 4 / taps.sum()
    for phase in range(4):
        phase_bound = max(sum(abs(np.convolve(paths[:, ear, source], taps[phase::4])).sum()
                              for source in (0, 1)) for ear in (0, 1))
        bound = max(bound, phase_bound)
    return 20 * np.log10(bound)


class TightKickTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def generate(self, directory, *args):
        root = self.root / directory
        existing = {p: p.read_bytes() for p in (root / "output").glob("*.json")}
        argv = [blend.__file__, *args, "--out", str(root)]
        with patch.object(sys, "argv", argv), redirect_stdout(io.StringIO()):
            blend.main()
        path, = set((root / "output").glob("*.json")) - existing.keys()
        self.assertEqual({p for p in root.rglob("*") if p.is_file()}, {path, *existing})
        for previous, contents in existing.items():
            self.assertEqual(previous.read_bytes(), contents)
        self.assertFalse((root / "irs").exists())
        cfg = json.loads(path.read_text())["output"]
        self.assertEqual(set(cfg), {"plugins_order", "blocklist", *cfg["plugins_order"]})
        self.assertNotIn("convolver", json.dumps(cfg))
        self.assertNotIn("kernel-name", json.dumps(cfg))
        plugin_types = {plugin.partition("#")[0] for plugin in cfg["plugins_order"]}
        self.assertTrue({"reverb", "bass_enhancer"}.isdisjoint(plugin_types), plugin_types)
        return path.stem, cfg

    def tight_kick(self, directory, *args):
        return self.generate(directory, "--tight-kick", "--compute", "cpu", *args)

    def assert_prebuilt_matches(self, name, generated):
        prebuilt = Path(blend.__file__).parent / "presets" / f"{name}.json"
        saved = json.loads(prebuilt.read_text())["output"]
        self.assertEqual(saved["plugins_order"], generated["plugins_order"])
        self.assertEqual(saved["level_meter#0"], generated["level_meter#0"])
        frequencies = np.geomspace(20, 20000, 1000)
        # Independent fits can cross a 0.1 dB trim step. Compare the exported
        # playback level in each ear, including all EQ stages and gain controls.
        stored = eq_matrix(saved, frequencies, 48000)
        actual = eq_matrix(generated, frequencies, 48000)
        for stereo_input in ((1, 1), (1, -1)):
            ratio = (stored @ stereo_input) / (actual @ stereo_input)
            np.testing.assert_allclose(20 * np.log10(abs(ratio)), 0, atol=0.2)
        for preset in (saved, generated):
            self.assertLessEqual(transient_bound_db(preset, 48000), -0.99)

    def test_universal_tone_and_autotune_at_design_rates(self):
        # Samples from the original Universal Tight Kick S26+ FIR, in dB before its input trim.
        hz = np.array([20, 32, 55, 80, 125, 160, 230, 300, 500, 1000, 1250, 2330, 4200,
                       5150, 6250, 9000, 13250, 16000, 18000, 20000])
        target_side = [7.61, 12.66, 14.56, 12.64, 5.81, 1.11, -2.59, -1.89, -0.19, 2.80,
                       2.42, 3.28, 2.84, 2.20, 3.45, 4.24, 2.33, 3.47, 3.80, 3.83]
        target_mid_lift = [0, 0, 0, 0, 0, 0, 0, 0, 0, 1.12, 1.63, 1.21, -0.43, -0.36, 0, 0, 0, 0, 0, 0]
        for rate in blend.GRAPH_RATES:
            with self.subTest(rate=rate):
                name, cfg = self.tight_kick(str(rate), "--universal", "--ir-rate", str(rate))
                if rate != 48000:
                    self.assertIn(f"{rate} Hz", name)
                self.assertFalse(any("compressor" in key or "limiter" in key for key in cfg["plugins_order"]))
                self.assertAlmostEqual(bass_excess(cfg, rate), 5, delta=0.04)
                eq = cfg["midside_equalizer#0"]
                self.assertNotEqual(eq["input-gain"], -7.0)
                self.assertLessEqual(transient_bound_db(cfg, rate), -0.99)
                base_eq = deepcopy(eq)
                # Remove just the common safety shelf to check the original tuning.
                for channel in ("mid", "side"):
                    band = base_eq[channel][f"band{eq['num-bands'] - 1}"]
                    if band["type"] == "Lo-shelf" and band["frequency"] == 125 and band["gain"] < 0:
                        band["type"] = "Off"
                if rate == 48000:
                    prebuilt = Path(blend.__file__).parent / "presets" / f"{name}.json"
                    self.assertEqual(cfg, json.loads(prebuilt.read_text())["output"])
                    self.assertEqual(eq["num-bands"], 13)
                    for i in range(9):
                        self.assertEqual(eq["mid"][f"band{i}"], eq["side"][f"band{i}"])
                    for i, (frequency, gain, q) in enumerate(((1250, 1.4, 1.4), (2330, 1.15, 1.3),
                                                              (4200, -0.8, 1.15)), start=9):
                        band = eq["mid"][f"band{i}"]
                        self.assertEqual((band["type"], band["frequency"], band["gain"], band["q"]),
                                         ("Bell", frequency, gain, q))
                        self.assertEqual(eq["side"][f"band{i}"]["type"], "Off")
                mid = eq_response(base_eq, "mid", hz, rate)
                side = eq_response(base_eq, "side", hz, rate)
                delta = 20 * np.log10(abs(side)) - target_side
                np.testing.assert_allclose(delta - np.median(delta), 0, atol=1.0)
                np.testing.assert_allclose(20 * np.log10(abs(mid / side)), target_mid_lift, atol=0.45)

    def test_calibrated_universal_transient_headroom(self):
        calibration = self.root / "neutral.txt"
        calibration.write_text("Filter 1: ON PK Fc 950 Hz Gain 0 dB Q 1.3\n")
        for rate in (44100, 48000, 96000):
            with self.subTest(rate=rate):
                _, cfg = self.tight_kick(f"calibrated-{rate}", "--universal", "--eq", str(calibration),
                                         "--ir-rate", str(rate))
                self.assertNotIn("limiter#0", cfg)
                # Recover a full second of native IIR response. Each input may take either
                # polarity on every sample, so sum the absolute taps for each path to one ear.
                for playback_rate in ((rate, 192000) if rate == 48000 else (rate,)):
                    self.assertLessEqual(transient_bound_db(cfg, playback_rate), -0.99)

    def test_universal_limiter_options_and_level(self):
        prefix = "Blend Tight Kick Galaxy S26+ Vocals"
        name, default = self.tight_kick("default", "--universal")
        named, explicit = self.tight_kick("explicit", "--hp", "none", "--no-limiter")
        limited_name, limited = self.tight_kick("limited", "--universal", "--limiter")
        alias_name, adjusted = self.tight_kick("level", "--hp", "None", "--level", "1", "--louder")
        self.assertEqual(name, f"{prefix} (Universal)")
        self.assertEqual(named, f"{prefix} (Universal, No Limiter)")
        self.assertEqual(limited_name, f"{prefix} (Universal, Limiter)")
        self.assertEqual(alias_name, name)
        self.assertEqual(default, explicit)
        self.assertNotIn("limiter#0", default)
        self.assertIn("limiter#0", limited["plugins_order"])
        self.assertFalse(limited["limiter#0"]["bypass"])
        eq = default["midside_equalizer#0"]
        expected = deepcopy(default)
        expected["midside_equalizer#0"]["input-gain"] += 2.5
        self.assertEqual(adjusted, expected)
        self.assertEqual(default["plugins_order"], [p for p in limited["plugins_order"] if p != "limiter#0"])
        self.assertEqual(limited["plugins_order"], ["midside_equalizer#0", "limiter#0", "level_meter#0"])
        self.assertEqual(default["level_meter#0"], limited["level_meter#0"])
        limited_eq = limited["midside_equalizer#0"]
        self.assertEqual(limited_eq["mid"], eq["mid"])
        self.assertEqual(limited_eq["side"], eq["side"])
        frequencies = np.fft.rfftfreq(48000, 1 / 48000)
        self.assertLessEqual(peak_db(limited, frequencies).max(), limited["limiter#0"]["threshold"] - 1.99)

    def test_custom_eq_and_device_targets(self):
        eq_path = self.root / "calibration.txt"
        eq_path.write_text("Filter 1: ON PK Fc 950 Hz Gain 5 dB Q 1.3\n")
        _, custom = self.tight_kick("custom", "--eq", str(eq_path))
        _, default = self.tight_kick("uncalibrated", "--universal")
        self.assertEqual(custom["plugins_order"], default["plugins_order"])
        hz = np.array([4000., 950.])
        for channel in ("mid", "side"):
            ref = eq_response(default["midside_equalizer#0"], channel, hz, 48000)
            actual = eq_response(custom["midside_equalizer#0"], channel, hz, 48000)
            difference = 20 * np.log10(abs(actual / ref))
            self.assertAlmostEqual(difference[1] - difference[0], 5, delta=1.25)
        _, other_mids = self.tight_kick("other-mids", "--universal", "--samsung-mids")
        self.assertAlmostEqual(bass_excess(other_mids), 5.0, delta=0.05)
        target_response = {}
        bass_hz = np.array([55., 125.])
        for target, flags in (("airpods", ["--galaxy-s26-plus"]), ("laptop", ["--speakers", "laptop"])):
            with self.subTest(target=target):
                _, cfg = self.tight_kick(target, *flags)
                self.assertIn("limiter#0", cfg["plugins_order"])
                sub_bass = cfg["multiband_compressor#1"]
                self.assertEqual(sub_bass["band0"]["makeup"], 3.3 if target == "laptop" else 0.0)
                self.assertEqual(sub_bass["bypass"], target != "laptop")
                self.assertIn("level_meter#0", cfg["plugins_order"])
                target_response[target] = abs(eq_response(cfg["midside_equalizer#0"], "mid", bass_hz, 48000))
        universal_bass = abs(eq_response(default["midside_equalizer#0"], "mid", bass_hz, 48000))
        self.assertLess(target_response["laptop"][0], 0.35 * universal_bass[0])
        self.assertGreater(target_response["laptop"][1], 1)

    def test_airpods_max_2_uses_airpods_calibration_with_its_own_chain(self):
        first_name, first = self.tight_kick("first-gen", "--hp", "AirPods Max")
        name, second = self.tight_kick("second-gen", "--hp", "AirPods Max 2")
        self.assertNotEqual(name, first_name)
        self.assertTrue(name.endswith("Galaxy S26+ Vocals (AirPods Max 2)"), name)
        self.assertIn("multiband_compressor#1", first["plugins_order"])
        self.assertIn("limiter#0", first["plugins_order"])
        self.assertEqual(second["plugins_order"], ["midside_equalizer#0", "level_meter#0"])
        eq = second["midside_equalizer#0"]
        self.assertNotEqual(eq["input-gain"], -7.0)
        self.assertEqual(eq["mid"], first["midside_equalizer#0"]["mid"])
        self.assertEqual(eq["side"], first["midside_equalizer#0"]["side"])
        self.assertAlmostEqual(bass_excess(second), 5, delta=0.05)
        self.assert_prebuilt_matches(name, second)

        alias, trimmed = self.tight_kick("alias", "--hp", "Apple_AirPods_Max_2", "--no-limiter", "--level", "-2")
        self.assertEqual(alias, name.replace("(AirPods Max 2)", "(AirPods Max 2, No Limiter)"))
        expected = deepcopy(second)
        expected["midside_equalizer#0"]["input-gain"] -= 2
        self.assertEqual(trimmed, expected)
        limited_name, limited = self.tight_kick("limited-max2", "--hp", "AirPods Max 2", "--limiter")
        self.assertEqual(limited_name, name.replace("(AirPods Max 2)", "(AirPods Max 2, Limiter)"))
        self.assertEqual(limited["plugins_order"], ["midside_equalizer#0", "limiter#0", "level_meter#0"])
        self.assertFalse(limited["limiter#0"]["bypass"])
        limited_eq = limited["midside_equalizer#0"]
        self.assertEqual(limited_eq["mid"], eq["mid"])
        self.assertEqual(limited_eq["side"], eq["side"])
        self.assertLessEqual(peak_db(limited, np.geomspace(5, 23999, 8192)).max(),
                             limited["limiter#0"]["threshold"] - 1.99)

    def test_universal_binaural_variant(self):
        with patch.object(blend, "index", side_effect=AssertionError("unexpected ASH index lookup")), \
             patch.object(blend, "fetch", side_effect=AssertionError("unexpected ASH filter fetch")):
            _, regular = self.tight_kick("shared", "--universal")
            _, airpods = self.tight_kick("shared", "--hp", "AirPods Max 2")
            name, binaural = self.tight_kick("shared", "--universal", "--binaural")
            alias, trimmed = self.tight_kick("alias", "--hp", "none", "--binaural", "--level", "-2")
        self.assertEqual(name, "Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (Universal)")
        self.assertEqual(alias, name)
        self.assertEqual(binaural["plugins_order"], ["midside_equalizer#0", "level_meter#0"])
        eq = binaural["midside_equalizer#0"]
        self.assertNotEqual(eq["input-gain"], -7.0)
        self.assertAlmostEqual(bass_excess(binaural), 5, delta=0.05)
        expected = deepcopy(binaural)
        expected["midside_equalizer#0"]["input-gain"] -= 2
        self.assertEqual(trimmed, expected)
        self.assert_prebuilt_matches(name, binaural)

        hz = np.array([500., 3000., 12000.])
        for channel in ("mid", "side"):
            response = eq_response(eq, channel, hz, 48000)
            regular_response = eq_response(regular["midside_equalizer#0"], channel, hz, 48000)
            self.assertGreater(np.ptp(20 * np.log10(abs(response / regular_response))), 1.0)
            # Removing the saved AirPods correction produces these changes relative
            # to 500 Hz, measured from the bundled average calibration.
            max_response = eq_response(airpods["midside_equalizer#0"], channel, hz, 48000)
            delta_db = 20 * np.log10(abs(response / max_response))
            np.testing.assert_allclose(delta_db - delta_db[0], [0, -1.78, 5.22], atol=1.0)

    def test_limiter_flags_reject_unsupported_targets_and_conflicts(self):
        other = (["--binaural"], ["--tight-kick"], ["--tight-kick", "--hp", "AirPods Max"],
                 ["--tight-kick", "--speakers", "laptop"])
        invalid = [opts + [flag] for opts in other for flag in ("--limiter", "--no-limiter")]
        for target in (["--universal"], ["--hp", "AirPods Max 2"]):
            invalid.append(["--tight-kick", *target, "--limiter", "--no-limiter"])
        for args in invalid:
            with self.subTest(args=args), redirect_stderr(io.StringIO()) as stderr:
                with self.assertRaises(SystemExit):
                    self.generate("invalid", *args)
                self.assertIn(args[-1], stderr.getvalue())
        self.assertFalse(any(self.root.rglob("*.json")))

    def test_binaural_tight_kick_preserves_each_ears_correction(self):
        measurement = "HpCFs/FIRs_Stereo/Fixture/HpCF_Fixture_Stereo.wav"
        filters = [blend.minphase(blend.biquad_db("PK", 3300, gain, 0.85)) for gain in (-6, 6)]
        measured = {measurement: (48000, np.column_stack(filters))}
        with patch.object(blend, "index", return_value=[measurement]), \
             patch.object(blend, "fetch", side_effect=measured.__getitem__):
            name, cfg = self.tight_kick("measured-binaural", "--binaural", "--hp", "Fixture Stereo",
                                        "--galaxy-s26-plus")
        self.assertTrue(name.startswith("Blend Atmos Binaural Tight Kick"))
        self.assertTrue(name.endswith("(Fixture Stereo)"))
        self.assertTrue(cfg["multiband_compressor#1"]["bypass"])
        self.assertEqual(cfg["multiband_compressor#1"]["band0"]["makeup"], 0)
        matrix = eq_matrix(cfg, np.array([600., 3300.]), 48000)
        for stereo_input in ((1, 1), (1, -1)):
            ears = matrix @ stereo_input
            right_minus_left = 20 * np.log10(abs(ears[:, 1] / ears[:, 0]))
            self.assertLess(abs(right_minus_left[0]), 2)
            self.assertGreater(right_minus_left[1] - right_minus_left[0], 7)

    def test_strong_upper_bass_peak_meets_target_and_keeps_existing_bands(self):
        correction = self.root / "resonant-headphone.txt"
        correction.write_text("Filter 1: ON PK Fc 123 Hz Gain 24 dB Q 1.8\n")
        args = ("--binaural", "--eq", str(correction))
        with patch.object(blend, "shape_headphone_bass", return_value=0.0):
            _, original = self.generate("baseline", *args)
        _, tuned = self.generate("tuned", *args)
        self.assertGreater(bass_excess(original), 20)
        self.assertAlmostEqual(bass_excess(tuned), 5, delta=0.05)
        for channel in ("left", "right"):
            for key, original_band in original["equalizer#0"][channel].items():
                self.assertEqual(tuned["equalizer#0"][channel][key], original_band)
        stages = [(name, deepcopy(tuned[name])) for name in tuned["plugins_order"]]
        self.assertEqual(blend.shape_headphone_bass(stages, 48000), 0)
        self.assertEqual(stages, [(name, tuned[name]) for name in tuned["plugins_order"]])

    def test_resolved_model_controls_gain_and_wireless_calibration(self):
        # Synthetic measurements distinguish the selected calibration from its
        # display label and keep this normal CLI regression independent of ASH.
        wired = "HpCFs/FIRs_Stereo/SteelSeries/HpCF_SteelSeries_Arctis_Nova_Pro.wav"
        dark = "HpCFs/FIRs_Stereo/Fixture/HpCF_Fixture_Dark.wav"
        bright = "HpCFs/FIRs_Stereo/Fixture/HpCF_Fixture_Bright.wav"
        harman = "Additional_Filters/FIRs_Stereo/Diffuse-Field_Target_to_Harman_Target.wav"
        flat = np.ones((1, 2))
        measurements = {wired: flat, harman: flat}
        for model, gain in ((dark, -6), (bright, 6)):
            impulse = blend.minphase(blend.biquad_db("PK", 3300.0, gain, 0.85))
            measurements[model] = np.column_stack((impulse, impulse))
        hz = np.array([600., 3300.])
        eq_file = Path(blend.__file__).parent / "Arctis Nova Pro Wireless Bass.txt"
        normal_eq = eq_file.with_name("Arctis Nova Pro Wireless.txt")
        utf16_eq = self.root / "exported-correction.txt"
        utf16_eq.write_text(normal_eq.read_text(), encoding="utf-16")
        personal = self.root / "personal.txt"
        personal.write_text("Filter 1: ON PK Fc 2900 Hz Gain 4 dB Q 1.3\n")
        combined = self.root / "combined.txt"
        combined.write_text(normal_eq.read_text() + "\n" + personal.read_text())
        with patch.object(blend, "index", return_value=list(measurements)), \
             patch.object(blend, "fetch", side_effect=lambda path: (48000, measurements[path])):
            for mode in ("--no-room", "--binaural"):
                curves = []
                gains = []
                for label in ("Dark", "Bright"):
                    _, cfg = self.generate(f"{mode}-{label}", mode, "--hp", label, "--name", "SteelSeries Arctis Nova Pro")
                    gain = cfg["equalizer#0"]["input-gain"]
                    self.assertNotEqual(gain, -7)
                    gains.append(gain)
                    self.assertNotIn("crossfeed#0", cfg)
                    curves.append(peak_db(cfg, hz))
                diff = curves[1] - curves[0]
                self.assertGreater(diff[1] - diff[0], 8, mode)
                if mode == "--binaural":
                    self.assertLess(gains[1], gains[0] - 3)

            wireless_name, wireless = self.generate("wireless", "--no-room", "--hp", "Arctis Nova Pro Wireless",
                                                    "--name", "My headphones", "--bass", "15")
            manual_name, manual = self.generate("manual", "--no-room", "--hp", "arctis nova pro",
                                                "--eq", str(normal_eq), "--name", "My headphones", "--bass", "15")
            self.assertEqual(wireless_name, manual_name)
            self.assertEqual(wireless, manual)
            _, utf16 = self.generate("utf16", "--no-room", "--hp", "Arctis Nova Pro Wireless",
                                     "--eq", str(utf16_eq), "--bass", "15")
            self.assertEqual(utf16, wireless)
            _, layered = self.generate("layered", "--no-room", "--hp", "Arctis Nova Pro Wireless",
                                       "--eq", str(personal), "--bass", "15")
            _, combined_cfg = self.generate("combined", "--no-room", "--hp", "Arctis Nova Pro",
                                            "--eq", str(combined), "--bass", "15")
            self.assertEqual(layered, combined_cfg)
            _, louder = self.generate("louder-nova", "--no-room", "--hp", "Arctis Nova Pro Wireless",
                                      "--bass", "15", "--level", "-2", "--louder")
            expected = deepcopy(wireless)
            expected["equalizer#0"]["input-gain"] = -7.5
            self.assertEqual(louder, expected)
            _, bass = self.generate("bass", "--no-room", "--hp", "SteelSeries Arctis Nova Pro Wireless",
                                    "--eq", str(eq_file), "--bass", "15")
            _, speech = self.generate("speech", "--no-room", "--hp", "Arctis Nova Pro Wireless",
                                      "--modes", "voice", "--eq", str(eq_file), "--bass", "15")
            for cfg, target in ((wireless, 5), (bass, 7), (speech, 3)):
                self.assertEqual(cfg["equalizer#0"]["input-gain"], -7)
                self.assertAlmostEqual(bass_excess(cfg), target, delta=0.05)
                self.assertLessEqual(peak_db(cfg, np.geomspace(10, 23999, 8192)).max(),
                                     cfg["limiter#0"]["threshold"] - 1.99)

    def test_unlisted_headphone_uses_only_the_supplied_correction(self):
        harman = "Additional_Filters/FIRs_Stereo/Diffuse-Field_Target_to_Harman_Target.wav"
        calibration = self.root / "owner-measurement.txt"
        calibration.write_text("Filter 1: ON PK Fc 2900 Hz Gain 4 dB Q 1.3\n")
        measured = {harman: np.ones((1, 2))}
        with patch.object(blend, "index", return_value=[]), \
             patch.object(blend, "fetch", side_effect=lambda path: (48000, measured[path])):
            name, unknown = self.generate("unknown", "--no-room", "--hp", "Unlisted Model")
            _, flat = self.generate("neutral", "--no-room", "--hp", "none")
            _, unknown_nova = self.generate("unknown-nova", "--no-room", "--hp", "SteelSeries Arctis Nova Unlisted")
            _, calibrated = self.generate("calibrated", "--no-room", "--hp", "Unlisted Model", "--eq", str(calibration))
            _, from_eq = self.generate("from-file", "--no-room", "--eq", str(calibration))
        self.assertIn("unlisted model", name.lower())
        self.assertIn("uncalibrated", name.lower())
        self.assertEqual(unknown, flat)
        self.assertEqual(unknown_nova, flat)
        self.assertEqual(calibrated, from_eq)
        hz = np.array([700., 2900.])
        correction = peak_db(calibrated, hz) - peak_db(unknown, hz)
        self.assertAlmostEqual(correction[1] - correction[0], 4, delta=0.8)

    def test_packaged_arctis_profiles_and_specialty_bells(self):
        directory = Path(blend.__file__).parent / "headset-presets" / "Arctis Nova Pro Wireless"
        paths = sorted(directory.rglob("*.json"))
        self.assertEqual(len(paths), 9)
        for path in paths:
            with self.subTest(preset=path.stem):
                cfg = json.loads(path.read_text())["output"]
                primary = next(cfg[k] for k in cfg["plugins_order"] if k.startswith(("equalizer#", "midside_equalizer#")))
                self.assertEqual(primary["input-gain"], -7)
                if "crossfeed#0" in cfg:
                    crossfeed = cfg["crossfeed#0"]
                    self.assertLessEqual(crossfeed["input-gain"], -24)
                    self.assertEqual(crossfeed["input-gain"] + crossfeed["output-gain"], 0)
                target = 3 if path.parent.name == "Voice" else 7 if "Bass" in path.stem else 5
                self.assertLessEqual(bass_excess(cfg), target + 0.05)
                self.assertLessEqual(peak_db(cfg, np.geomspace(10, 23999, 8192)).max(),
                                     cfg["limiter#0"]["threshold"] - 1.99)
                if "multiband_compressor#1" in cfg:
                    sub_bass = cfg["multiband_compressor#1"]
                    self.assertTrue(sub_bass["bypass"])
                    self.assertEqual(sub_bass["band0"]["makeup"], 0)
                if path.parent.name in ("Games", "Voice"):
                    self.assertFalse(cfg["multiband_compressor#0"]["bypass"])
                if "Bass Vocals Detail" in path.stem:
                    self.assertLess(primary["output-gain"], 0)
                    for channel in ("left", "right"):
                        settings = {(b["frequency"], b["gain"]) for b in primary[channel].values()
                                    if b["type"] == "Bell"}
                        self.assertTrue({(300, -2), (2800, 2.5), (10000, 2)} <= settings)

    def test_dry_and_spatial_routes(self):
        _, dry = self.generate("binaural", "--binaural")
        _, laptop = self.generate("laptop-loud", "--speakers", "laptop", "--levels", "loud")
        self.assertNotIn("crossfeed#0", dry)
        dry_db = peak_db(dry, np.geomspace(20, 20000, 257))
        self.assertLess(np.ptp(dry_db), 0.05)
        # A measured front pair, delayed opposite-ear arrival, and a decaying room tail.
        front = "BRIRs/R01/BRIR_R01_C1_True_Stereo.wav"
        rears = blend.direction_paths("R01", "C1", 135)
        harman = "Additional_Filters/FIRs_Stereo/Diffuse-Field_Target_to_Harman_Target.wav"
        samples = np.zeros((9600, 4))
        samples[24, [0, 3]] = 1
        samples[48, [1, 2]] = 0.45
        rng = np.random.default_rng(0)
        samples[600:] += rng.normal(size=(9000, 4)) * (0.02 * np.exp(-np.arange(9000) / 1800))[:, None]
        measured = {front: samples, rears[0]: samples[:, :2], rears[1]: samples[:, 2:],
                    harman: np.ones((1, 1))}
        with patch.object(blend, "index", return_value=list(measured)), \
             patch.object(blend, "fetch", side_effect=lambda path: (48000, measured[path])):
            _, no_room = self.generate("no-room", "--no-room", "--hp", "none")
            _, room = self.generate("room", "--surround", "--hp", "none")
            _, dry_atmos = self.generate("atmos", "--atmos", "--room", "R01", "--hp", "none",
                                         "--space", "0", "--levels", "fidelity")
        self.assertNotIn("crossfeed#0", no_room)
        crossfeed = room["crossfeed#0"]
        self.assertLessEqual(crossfeed["input-gain"], -24)
        self.assertEqual(crossfeed["input-gain"] + crossfeed["output-gain"], 0)
        for direct in (dry, no_room, dry_atmos, laptop):
            self.assertFalse(any(plugin.startswith("delay#") for plugin in direct["plugins_order"]))
        self.assertTrue({"equalizer#0", "midside_equalizer#0"}.intersection(room))
        delays = [plugin for plugin in room["plugins_order"] if plugin.startswith("delay#")]
        self.assertGreater(len(delays), 0)
        self.assertEqual(delays, [f"delay#{i}" for i in range(len(delays))])
        for plugin in delays:
            self.assertFalse(room[plugin]["bypass"])
            self.assertGreater(room[plugin]["time-l"], 0)
            self.assertGreater(room[plugin]["time-r"], 0)

    def test_failed_write_preserves_existing_preset(self):
        effects = [("level_meter#0", {"bypass": False})]
        blend.write_preset(self.root, "test", effects)
        target = self.root / "output" / "test.json"
        original = target.read_bytes()
        with patch.object(Path, "replace", side_effect=OSError("simulated publication failure")):
            with self.assertRaises(OSError):
                blend.write_preset(self.root, "test", [])
        self.assertEqual(target.read_bytes(), original)
        self.assertEqual(list((self.root / "output").iterdir()), [target])

    def test_spatial_eq_preserves_ear_balance(self):
        matrix = np.zeros((256, 4))
        matrix[24, [0, 3]] = 1
        matrix[37, [1, 2]] = 0.35
        symmetric = dict(blend.native_filters(matrix, spatial=True))
        self.assertIn("midside_equalizer#0", symmetric)
        self.assertIn("crossfeed#0", symmetric)
        self.assertNotIn("equalizer#0", symmetric)

        # LL and RL reach the left ear, LR and RR the right ear.
        asymmetric = dict(blend.native_filters(matrix * [0.8, 1.2, 0.8, 1.2], spatial=True))
        self.assertEqual(list(asymmetric), [*symmetric, "equalizer#0"])
        hz = np.array([80., 250., 1000., 4000., 12000.])
        left = eq_response(asymmetric["equalizer#0"], "left", hz, 48000)
        right = eq_response(asymmetric["equalizer#0"], "right", hz, 48000)
        np.testing.assert_allclose(20 * np.log10(abs(right / left)), 20 * np.log10(1.2 / 0.8), atol=0.15)
        np.testing.assert_allclose((abs(left)**2 + abs(right)**2) / 2, 1, atol=0.025)


if __name__ == "__main__":
    unittest.main()

# SPDX-License-Identifier: GPL-3.0-only
"""Estimate native EasyEffects crossfeed and room settings from a true-stereo response."""

import numpy as np
from scipy.signal import butter, sosfilt


def crossfeed_response(frequencies, rate, settings):
    """Linear mid and side magnitudes of the bs2b filter, for the upstream EQ fit."""
    # bs2b's direct path is a high shelf and its contralateral path a low pass.
    # Their sum and difference are the transfer functions for mid and side.
    feed = settings["feed"]
    cutoff = settings["fcut"]
    low_db = -3.0 - 5.0 * feed / 6.0
    cross_dc = 10 ** (low_db / 20)
    direct_dc = 10 ** ((low_db + feed) / 20)
    shelf_depth = 1 - direct_dc
    shelf_cutoff = cutoff * 2 ** ((low_db - 20 * np.log10(shelf_depth)) / 12)
    low_pole = np.exp(-2 * np.pi * cutoff / rate)
    high_pole = np.exp(-2 * np.pi * shelf_cutoff / rate)
    z_inv = np.exp(-2j * np.pi * np.asarray(frequencies) / rate)
    cross = cross_dc * (1 - low_pole) / (1 - low_pole * z_inv)
    direct = 1 - shelf_depth * (1 - high_pole) / (1 - high_pole * z_inv)
    return np.column_stack((np.abs(direct + cross), np.abs(direct - cross))) / (direct_dc + cross_dc)


def _room_reflections(band, arrival, rate):
    """Keep up to three measured reflection clusters per ear as fixed native delay taps."""
    power = band[:, :2] ** 2 + band[:, 2:] ** 2
    energy = np.vstack((np.zeros(2), np.cumsum(power, axis=0)))
    width = max(1, round(0.001 * rate))
    cluster = energy[width:] - energy[:-width]
    direct = energy[min(len(band), arrival + round(0.006 * rate))]
    plugins = []
    # Sample the decay without collecting an entire diffuse tail into one loud
    # slap. Later clusters are progressively quieter to keep transients distinct.
    for begin, end, cap_db in [(0.008, 0.024, -20.0), (0.024, 0.055, -25.0), (0.055, 0.130, -32.0)]:
        start = arrival + round(begin * rate)
        segment = cluster[start:arrival + round(end * rate)]
        if not len(segment):
            continue
        index = np.argmax(segment, axis=0)
        peak = segment[index, [0, 1]]
        ratio = np.divide(peak, direct, out=np.zeros(2), where=direct > 0)
        if max(ratio) < 1e-5:
            continue
        wet_db = np.round(np.clip(10 * np.log10(np.maximum(ratio, 1e-10)), -80.01, cap_db), 2)
        times = (start + index + width / 2 - arrival) * (1000.0 / rate)
        # Preserve the direct L/R balance, including any ear-specific correction.
        # The worst constructive sum of dry and wet then stays at or below unity.
        trim = np.floor(-100 * 20 * np.log10(1 + 10 ** (max(wet_db) / 20))) / 100
        settings = {
            "bypass": False, "input-gain": 0.0, "output-gain": float(trim),
            "mode-l": "Time", "mode-r": "Time", "dry-l": 0.0, "dry-r": 0.0,
            "wet-l": float(wet_db[0]), "wet-r": float(wet_db[1]),
            "time-l": round(float(times[0]), 2), "time-r": round(float(times[1]), 2),
            "invert-phase-l": False, "invert-phase-r": False,
        }
        plugins.append((f"delay#{len(plugins)}", settings))
    return plugins


def spatial_plugins(samples, rate, *, spatial=False, room=False, surround=0.0):
    """Estimate a symmetric speaker crossfeed and fixed reflections for headphone rooms.

    The caller knows whether the playback mode contains a room and whether its
    reflections were enabled. Tonal EQ or bass phase correction alone must never
    turn on room synthesis. Paths are ordered LL, LR, RL, RR.
    """
    if not spatial:
        return []
    samples = np.asarray(samples, dtype=float)
    if samples.ndim != 2 or samples.shape[1] != 4 or not len(samples):
        raise ValueError("Spatial analysis requires a non-empty four-path response")
    if not np.isfinite(samples).all() or not np.isfinite(rate) or rate < 8000:
        raise ValueError("Spatial analysis requires finite samples and a rate of at least 8 kHz")
    if not np.isfinite(surround) or not 0 <= surround <= 1:
        raise ValueError("Surround strength must be between 0 and 1")
    # The speech band locates the physical arrivals without deep bass ringing
    # from the reference or device correction being misidentified as a room.
    sos = butter(2, (350.0, min(5000.0, rate * 0.45)), btype="bandpass", fs=rate, output="sos")
    band = sosfilt(sos, samples, axis=0)
    direct = band[:, (0, 3)]
    direct_power = np.sum(direct ** 2, axis=1)
    if not np.any(direct_power):
        return []
    arrival = int(np.argmax(direct_power >= 0.1 * direct_power.max()))
    window = slice(max(0, arrival - round(rate * 0.001)), arrival + round(rate * 0.006))
    ipsi = direct[window]
    contra = band[window, 1:3]
    # Remove instantaneous leakage per input. A static M/S width matrix belongs
    # entirely in the EQ fit and does not warrant an extra acoustic crossfeed.
    ipsi_energy = np.sum(ipsi ** 2, axis=0)
    scale = np.divide(np.sum(ipsi * contra, axis=0), ipsi_energy,
                      out=np.zeros(2), where=ipsi_energy > 0)
    delayed_ratio = np.sum((contra - ipsi * scale) ** 2) / np.sum(ipsi_energy)
    plugins = []
    if delayed_ratio >= 0.01:
        # Larger attenuation weakens the opposite-ear feed for wider layouts.
        # Use whole dB as EasyEffects versions truncate the feed on application.
        attenuation = np.clip(-10 * np.log10(delayed_ratio), 5, 11) + 4 * surround
        plugins.append(("crossfeed#0", {
            # libbs2b clips internally at full scale. Keep the signal below that
            # point and restore its level in EasyEffects' floating-point output.
            "bypass": False, "input-gain": -24.0, "output-gain": 24.0,
            "fcut": 700, "feed": float(round(attenuation)),
        }))
    if room:
        plugins.extend(_room_reflections(band, arrival, rate))
    return plugins

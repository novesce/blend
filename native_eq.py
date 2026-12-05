# SPDX-License-Identifier: GPL-3.0-only
"""Fit the tonal response of a four-path stereo filter to EasyEffects parametric EQ."""

import numpy as np
from scipy.fft import next_fast_len
from scipy.optimize import brentq, least_squares
from scipy.signal import resample_poly, sosfilt


S26_VOCAL_BELLS = ((1250.0, 1.4, 1.4), (2330.0, 1.15, 1.3), (4200.0, -0.8, 1.15))


def _spectrum(kernel, rate):
    kernel = np.asarray(kernel)
    if (kernel.ndim != 2 or kernel.shape[1] != 4 or not kernel.size
            or not np.isfinite(kernel).all() or rate < 8000):
        raise ValueError("expected a finite LL/LR/RL/RR impulse response and a valid sample rate")
    nfft = next_fast_len(max(len(kernel), round(2 * rate)))
    return np.fft.rfftfreq(nfft, 1 / rate), np.fft.rfft(kernel, n=nfft, axis=0)


def _band_power(bins, power, rate):
    # Sample in narrow log-frequency bands. Averaging over the band reduces the
    # influence of sharp reflection notches while retaining the bass contour.
    freqs = np.geomspace(10, min(22000, 0.48 * rate), 400)
    probes = freqs[:, None] * 2 ** np.linspace(-1 / 32, 1 / 32, 9)
    averaged = np.column_stack([np.mean(np.interp(probes, bins, p), axis=1) for p in power.T])
    return freqs, averaged


def native_eq_curves(kernel, rate, *, mid_side=False):
    """Return frequencies, two output magnitudes in dB, and the input channel basis.

    LL/LR/RL/RR are ordered by input, then output. For a spatial matrix, measure
    the mean power reaching the two ears from a centered or opposite-polarity input.
    For two independent ear corrections, retain each ear's individual level.
    """
    bins, h = _spectrum(kernel, rate)
    if mid_side or np.any(kernel[:, 1:3]):
        basis = ("mid", "side")
        power = np.column_stack([np.mean(abs(h[:, :2] + sign * h[:, 2:]) ** 2, axis=1)
                                 for sign in (1, -1)])
    else:
        basis = ("left", "right")
        power = abs(h[:, [0, 3]]) ** 2

    freqs, averaged = _band_power(bins, power, rate)
    db = 10 * np.log10(np.maximum(averaged, 1e-12))
    return freqs, np.round(db, 3), basis


def _sos(kind, fc, gain, q, rate, playback=False):
    """RBJ coefficients used by the LSP APO direct-form biquads."""
    dtype = np.float32 if playback else np.float64
    w = dtype(2 * np.pi) * np.minimum(dtype(fc), dtype(rate * 0.49)) / dtype(rate)
    co, alpha = np.cos(w), np.sin(w) / (2 * dtype(q))
    a = np.sqrt(dtype(10 ** (gain / 20)))
    if kind == "Bell":
        coeffs = (1 + alpha * a, -2 * co, 1 - alpha * a, 1 + alpha / a, -2 * co, 1 - alpha / a)
    elif kind in ("Hi-pass", "Lo-pass"):
        sign = 1 if kind == "Hi-pass" else -1
        b = (1 + sign * co) / 2
        coeffs = (b, -sign * 2 * b, b, 1 + alpha, -2 * co, 1 - alpha)
    elif kind in ("Hi-shelf", "Lo-shelf"):
        sign = 1 if kind == "Hi-shelf" else -1
        beta = 2 * np.sqrt(a) * alpha
        b = a + 1 + sign * (a - 1) * co
        d = a + 1 - sign * (a - 1) * co
        coeffs = (a * (b + beta), -2 * a * ((a + 1) * co + sign * (a - 1)), a * (b - beta),
                  d + beta, -2 * ((a + 1) * co - sign * (a - 1)), d - beta)
    else:
        raise ValueError(f"unsupported EQ band type {kind!r}")
    sos = np.stack(np.broadcast_arrays(*coeffs), axis=-1) * (1 / np.asarray(coeffs[3]))[..., None]
    sos[..., 3] = 1.0
    return sos.astype(float)


def _response(sos, z):
    s = np.asarray(sos)[..., None, :]
    return (s[..., 0] + z * (s[..., 1] + z * s[..., 2])) / (1 + z * (s[..., 4] + z * s[..., 5]))


def _db(response):
    return 20 * np.log10(np.maximum(abs(response), 1e-12))


def _band(kind, fc, gain, q):
    return {"type": kind, "mode": "APO (DR)", "slope": "x1", "frequency": round(float(fc), 3),
            "gain": round(float(gain), 3), "q": round(float(q), 4)}


def _cascade(bands, rate, playback=False):
    return np.array([_sos(b["type"], b["frequency"], b["gain"], b["q"], rate, playback)
                     for b in bands if b["type"] != "Off"]).reshape(-1, 6)


def _fit_curve(freqs, target, rate, limit):
    """Add a bell or shelf where it reduces the largest accumulated fitting error."""
    if np.ptp(target) < 0.04:
        gain = float(np.mean(target))
        if abs(gain) < 0.03:
            return []
        if abs(gain) <= 24:
            # Complementary shelves at the same corner give a constant channel
            # gain using the native EQ's per-band controls.
            return [_band(kind, 1000.0, gain, 0.7071) for kind in ("Lo-shelf", "Hi-shelf")]
    z = np.exp(-2j * np.pi * freqs / rate)
    # Out-of-band end points constrain the skirts, but broad musical bands take priority.
    weights = np.where((freqs < 23) | (freqs > 20000), 0.28, 1.0)
    bands = []
    residual = target.copy()
    # Anchor a steep low-frequency rolloff at DC. A second-order high-pass
    # rises 40 dB per decade, which gives an initial estimate of its corner.
    if np.interp(20, freqs, target) - target[0] > 6:
        passband = np.percentile(target[(freqs >= 30) & (freqs <= 1000)], 90)
        corner = np.clip(freqs[0] * 10 ** ((passband - target[0]) / 40), 10, 1000)
        bands.append(_band("Hi-pass", corner, 0, 0.7071))
    # A deep treble cutoff should still reject Nyquist after exporting the EQ.
    if np.interp(freqs[-1] / 1.5, freqs, target) - target[-1] > 12:
        bands.append(_band("Lo-pass", freqs[-1] / 2, 0, 0.7071))
    for band in bands:
        residual -= _db(_response(_cascade([band], rate)[0], z))
    # Very narrow corrections below 30 Hz are ill-conditioned in the actual
    # single-precision backend at high playback rates. Fit that range with the
    # high-pass and the low-frequency skirts of broader bells and shelves.
    centers = np.geomspace(30, min(22000, 0.46 * rate), 92)
    candidates = []
    shapes = []
    for kind, qualities in (("Bell", (0.55, 1.1, 2.3, 4.8, 8.0)),
                            ("Lo-shelf", (0.7071,)), ("Hi-shelf", (0.7071,))):
        for q in qualities:
            candidates.extend((kind, fc, q) for fc in centers)
            shapes.extend(_db(_response(_sos(kind, centers, 1.0, q, rate), z)))
    shapes = np.array(shapes)
    weighted = shapes * weights
    norm = np.sqrt(np.einsum("ij,ij->i", weighted, weighted))
    def refine(kind, fc, gain, q, desired):
        cutoff = kind in ("Hi-pass", "Lo-pass")

        def quality(p):
            return min(np.exp(p[1]), max(1.0, np.exp(p[0]) / 40.0))

        def error(p):
            section = _sos(kind, np.exp(p[0]), 0.0 if cutoff else p[2], quality(p), rate)
            return weights * (_db(_response(section, z)) - desired)

        lo = [np.log(10 if cutoff else 30), np.log(0.35)]
        hi = [np.log(centers[-1]), np.log(9.0)]
        initial = [np.log(fc), np.log(q)]
        if not cutoff:
            lo.append(-24)
            hi.append(24)
            initial.append(gain)
        result = least_squares(error, np.clip(initial, lo, hi), bounds=(lo, hi),
                               max_nfev=15, ftol=0.001, xtol=0.0001)
        return _band(kind, np.exp(result.x[0]), 0.0 if cutoff else result.x[2], quality(result.x))

    while len(bands) < limit:
        if np.max(abs(residual) * weights) < 0.33:
            break
        dots = np.einsum("ij,j->i", weighted, weights * residual)
        pick = np.argmax(abs(dots) / norm)
        kind, fc, q = candidates[pick]
        gain = np.clip(dots[pick] / norm[pick] ** 2, -22.0, 22.0)
        band = refine(kind, fc, gain, q, residual)
        if abs(band["gain"]) < 0.04:
            break
        improvement = _db(_response(_cascade([band], rate)[0], z))
        if np.linalg.norm((residual - improvement) * weights) >= np.linalg.norm(residual * weights) - 0.01:
            break
        bands.append(band)
        residual -= improvement
        if len(bands) % 6 == 0 or len(bands) == limit:
            # Earlier bands can move after overlapping peaks have been fitted.
            # Refit each section against the residual with its own contribution removed.
            for i, old in enumerate(bands):
                desired = residual + _db(_response(_cascade([old], rate)[0], z))
                candidate = refine(old["type"], old["frequency"], old["gain"], old["q"], desired)
                new_residual = desired - _db(_response(_cascade([candidate], rate)[0], z))
                if np.linalg.norm(new_residual * weights) < np.linalg.norm(residual * weights):
                    bands[i], residual = candidate, new_residual
    return bands


def compact_universal_eq(kernel):
    """Use the measured 48 kHz Universal fit while it matches the current design."""
    # These nine sections were jointly fitted to the Universal side response.
    # Avoiding numerous tiny bass corrections reduces float error in the LSP EQ.
    common = [_band(kind, hz, gain, q) for kind, hz, gain, q in (
        ("Hi-pass", 21.2, 0.0, 0.549), ("Lo-shelf", 124.6, 12.21, 0.918),
        ("Hi-shelf", 691.2, 3.74, 0.882), ("Bell", 44.9, 3.16, 0.759),
        ("Bell", 209.9, -2.65, 1.234), ("Bell", 1377.4, -1.29, 1.684),
        ("Bell", 4617.1, -1.27, 1.538), ("Bell", 9452.0, 0.89, 1.937),
        ("Bell", 13095.9, -1.55, 1.876))]
    mid = common + [_band("Bell", *bell) for bell in S26_VOCAL_BELLS]
    hz, target, basis = native_eq_curves(kernel, 48000)
    audible = (hz >= 20) & (hz <= 20000)
    z = np.exp(-2j * np.pi * hz[audible] / 48000)
    if basis != ("mid", "side"):
        return None
    for bands, channel in zip((mid, common), target.T):
        actual = _db(np.prod(_response(_cascade(bands, 48000), z), axis=0))
        error = actual - channel[audible]
        if np.max(abs(error)) > 0.65 or np.sqrt(np.mean(error ** 2)) > 0.25:
            return None
    return _eq_settings(mid, common, basis)


def fit_native_eq(kernel, rate=48000, input_gain=0.0, instance=0, *, crossfeed=None):
    """Return the EasyEffects (instance name, settings) for a stereo impulse matrix.

    Input gain is separate from the impulse response. When an adjoining crossfeed
    is part of the preset, fit the residual tone after that processor's response.
    """
    f, db, channels = native_eq_curves(kernel, rate, mid_side=crossfeed is not None)
    if crossfeed is not None:
        from native_spatial import crossfeed_response
        db -= _db(crossfeed_response(f, rate, crossfeed))
    return _fit_eq_channels(f, db, channels, rate, input_gain, instance)


def fit_ear_balance(kernel, rate=48000, *, mid_side=False, instance=0):
    """Correct each ear's average power after an M/S EQ and symmetric spatial effects."""
    if not mid_side and not np.any(kernel[:, 1:3]):
        return None
    bins, h = _spectrum(kernel, rate)
    power = abs(h[:, :2]) ** 2 + abs(h[:, 2:]) ** 2
    f, averaged = _band_power(bins, power, rate)
    # Independent L/R input energy adds. The main EQ already reproduces its
    # average across ears; only redistribute the two outputs around that mean.
    mean_power = averaged.mean(axis=1, keepdims=True)
    ratio = np.divide(averaged, mean_power, out=np.ones_like(averaged), where=mean_power > 1e-12)
    db = np.round(10 * np.log10(np.maximum(ratio, 1e-6)), 3)
    if np.max(abs(db)) < 0.12:
        return None
    return _fit_eq_channels(f, db, ("left", "right"), rate, 0.0, instance)


def _fit_eq_channels(f, db, channels, rate, input_gain, instance):
    # One gain control preserves a broadband level without spending any EQ bands.
    reference = db[:, 1] if np.ptp(db[:, 1]) < 0.04 else db[(f >= 300) & (f <= 4000)]
    offset = round(float(np.clip(np.median(reference), -36, 36)), 3)
    db = np.round(db - offset, 3)
    delta = db[:, 0] - db[:, 1]
    share = np.any(delta) and np.max(abs(delta)) < 12
    second = _fit_curve(f, db[:, 1], rate, 24 if share else 32)
    # Share the exact common filters between ears for similar responses. This
    # avoids spurious phase differences in symmetric stereo and centered vocals.
    if not np.any(delta):
        first = second.copy()
    elif share:
        first = second + _fit_curve(f, delta, rate, 32 - len(second))
    else:
        first = _fit_curve(f, db[:, 0], rate, 32)
    return _eq_settings(first, second, channels, offset, input_gain, instance)


def _eq_settings(first, second, channels, offset=0.0, input_gain=0.0, instance=0):
    count = max(1, len(first), len(second))
    name = "equalizer" if channels[0] == "left" else "midside_equalizer"
    cfg = {"bypass": False, "mode": "IIR", "decramp": "Off", "num-bands": count,
           "split-channels": first != second, "balance": 0.0,
           "input-gain": float(input_gain), "output-gain": offset}
    for channel, bands in zip(channels, (first, second)):
        cfg["pitch-" + channel] = 0.0
        cfg[channel] = {f"band{i}": bands[i] if i < len(bands) else {"type": "Off"} for i in range(count)}
    return f"{name}#{instance}", cfg


def eq_peak_bound(plugin, rate, *, transients):
    """Linear output bound for the native EQ, before its separate input trim.

    Include the stereo matrix, EQ output gain and both inputs adding in phase.
    For transients, bound sample peaks and the four phases of a reconstructed waveform.
    """
    cfg = plugin[1] if isinstance(plugin, tuple) else plugin
    return headphone_eq_bound([("equalizer#0", cfg)], rate, transients=transients)


def _eq_groups(plugins):
    """Combine adjacent native EQs in the same channel basis; keep their scalar gain separate."""
    groups, gain, previous = [], 0.0, None
    for name, cfg in plugins:
        if cfg.get("bypass", False):
            continue
        if not name.startswith(("equalizer#", "midside_equalizer#")):
            previous = None
            continue
        channels = ("mid", "side") if "mid" in cfg else ("left", "right")
        # The caller sets the first input trim after measuring the filters.
        gain += cfg["output-gain"] + (cfg["input-gain"] if groups else 0.0)
        if channels != previous:
            groups.append((channels, [[], []]))
        for channel, bands in zip(channels, groups[-1][1]):
            bands.extend(cfg[channel][f"band{i}"] for i in range(cfg["num-bands"]))
        previous = channels
    return groups, gain


def _stereo_magnitude(filters, z, mid_side):
    a, b = [np.prod(_response(bank, z), axis=0) for bank in filters]
    return (abs(a + b) + abs(a - b)) / 2 if mid_side else np.maximum(abs(a), abs(b))


def headphone_eq_bound(plugins, rate, *, transients):
    """Linear EQ gain bound excluding the primary input trim and non-EQ effects.

    A shared bass shelf next to the primary EQ is part of the same cascade.
    Separate ear EQs or intervening effects require independent EQ bounds.
    """
    groups, gain = _eq_groups(plugins)
    bound = 10 ** (gain / 20)
    for channels, bands in groups:
        # LSP's single-precision bass poles can differ from the design model.
        bound *= max(_stereo_peak([_cascade(b, rate, playback) for b in bands],
                                  rate, channels[0] == "mid", transients)
                     for playback in (False, True))
    return float(bound)


def shape_headphone_bass(plugins, rate, *, target_db=5.0):
    """Attenuate excessive bass with shared 125 Hz low shelving filters.

    Target the 20–140 Hz peak relative to the median over 400–1500 Hz.
    Return the total shelf attenuation in dB, or zero when already on target.
    """
    groups, gain = _eq_groups(plugins)
    if not groups:
        return 0.0
    bass = np.geomspace(20, 140, 257)
    mids = np.geomspace(400, 1500, 129)
    z = np.exp(-2j * np.pi * np.r_[bass, mids] / rate)
    db = np.full(z.size, gain)
    for channels, bands in groups:
        db += _db(_stereo_magnitude([_cascade(b, rate) for b in bands], z, channels[0] == "mid"))

    def excess(shaped):
        return shaped[:bass.size].max() - np.median(shaped[bass.size:]) - target_db

    if excess(db) <= 0.02:
        return 0.0

    def shelf_response(gain):
        return _db(_response(_sos("Lo-shelf", 125.0, gain, 0.7071, rate), z))

    # Fit the smallest number of equal-gain sections. A peak near the shelf
    # corner only receives about half its DC cut; one band can run out of range.
    # Sharing the cut evenly keeps the transition narrower than a saturated
    # section followed by a shallow one.
    full_cut = shelf_response(-24.0)
    for sections in range(1, 33):
        remaining = excess(db + sections * full_cut)
        if remaining <= 0:
            break
    else:
        raise ValueError(f"Bass peak exceeds the {target_db:g} dB target by {remaining:.2f} dB "
                         "even with 32 full-cut 125 Hz shelves. Reduce the source EQ boost.")
    gain = brentq(lambda g: excess(db + sections * shelf_response(g)), -24, 0)
    shelf_gain = np.floor(100 * gain) / 100
    shelf = _band("Lo-shelf", 125.0, shelf_gain, 0.7071)
    index, (name, primary) = next((i, entry) for i, entry in enumerate(plugins)
                                  if entry[0].startswith(("equalizer#", "midside_equalizer#"))
                                  and not entry[1].get("bypass", False))
    channels = groups[0][0]
    count = primary["num-bands"]
    available = min(32 - count, sections)
    for i in range(count, count + available):
        for ch in channels:
            primary[ch][f"band{i}"] = shelf.copy()
    primary["num-bands"] = count + available
    if sections > available:
        # Keep every fitted band. Match the primary's basis so its cascade
        # (including phase) can still be measured jointly for headroom.
        names = {key for key, _ in plugins}
        prefix = name.split("#")[0]
        instance = next(i for i in range(len(names) + 1) if f"{prefix}#{i}" not in names)
        left = [shelf.copy() for _ in range(sections - available)]
        right = [shelf.copy() for _ in left]
        plugins.insert(index + 1, _eq_settings(left, right, channels, instance=instance))
    return round(float(-sections * shelf_gain), 2)


def _stereo_peak(filters, rate, mid_side, transients):
    if transients:
        sections = [s for bank in filters for s in bank]
        radius = max((max(abs(np.roots(s[3:]))) for s in sections), default=0)
        # More than 45 time constants also cover the tails of cascaded filters.
        if radius >= 1:
            return np.inf
        length = max(128, int(np.ceil(48 / (1 - radius))))
        # The 4x reconstruction filter extends ten input samples on either side.
        impulse = np.zeros(length + 32)
        impulse[16] = 1.0
        a, b = [sosfilt(bank, impulse) if len(bank) else impulse for bank in filters]
        a, b = [resample_poly(channel, 4, 1, window=("kaiser", 12)).reshape(-1, 4)
                for channel in (a, b)]
        # Each original sample may take either sign. Sum each reconstruction
        # phase separately, then retain the largest possible stereo output.
        peaks = (np.maximum(abs(a), abs(b)).sum(axis=0) if mid_side else
                 np.maximum(abs(a).sum(axis=0), abs(b).sum(axis=0)))
        bound = peaks.max()
    else:
        hz = np.r_[0.0, np.geomspace(1.0, rate * 0.5, 8192)]
        z = np.exp(-2j * np.pi * hz / rate)
        bound = np.max(_stereo_magnitude(filters, z, mid_side))
    return bound

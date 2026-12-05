#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Copyright (C) 2026 novesce
"""Build EasyEffects stereo playback presets for headphones, IEMs and speakers.

  python3 blend.py                       # Blend Fidelity (AirPods Max), for ordinary stereo
  python3 blend.py --hp hd600            # select the headphone correction for your model
  python3 blend.py --no-room             # full Blend tuning with independent left/right playback
  python3 blend.py --surround            # Blend Fidelity Surround, for ordinary stereo on headphones
  python3 blend.py --surround --fit      # also compare the small/large ear fits
  python3 blend.py --atmos               # native stereo preset derived from the R32 Atmos speaker measurements
  python3 blend.py --atmos --modes movie # cinema-tuned Atmos voicing with stronger center presence
  python3 blend.py --atmos --binaural    # loud Atmos Blend tuning with 100% binaural ear separation (no crossfeed)
  python3 blend.py --binaural            # headphones: audio already spatialized by the player
  python3 blend.py --binaural-bass       # Binaural's ear separation with Fidelity's low end
  python3 blend.py --tight-kick          # generate Tight Kick with Galaxy Mids Voice Focus Plus
  python3 blend.py --tight-kick --galaxy-s26-plus  # generate Galaxy S26+ Vocals for Tight Kick
  python3 blend.py --tight-kick --hp 'AirPods Max 2'  # AirPods EQ with automatic headroom, no dynamics
  python3 blend.py --tight-kick --universal  # Galaxy S26+ Vocals for an uncalibrated stereo output
  python3 blend.py --tight-kick --universal --bass-profile combined  # Combined Bass for stereo headphones
  python3 blend.py --tight-kick --universal --bass-profile tactile  # Combined Bass with tactile attack detail
  python3 blend.py --tight-kick --universal --binaural  # Atmos Binaural Tight Kick for other headphones
  python3 blend.py --tight-kick --universal --limiter  # opt into a final peak limiter
  python3 blend.py --tight-kick --hp hd600  # adapt to a measured headphone or IEM
  python3 blend.py --tight-kick --speakers laptop  # protect small speakers; use desktop for full-range speakers
  python3 blend.py --tight-kick --eq my-headphones.txt  # use a local calibration
  python3 blend.py --tight-kick --universal --compute cuda  # require CUDA during generation
  python3 blend.py --tight-kick --universal --ir-rate 96000  # for a PipeWire graph running at 96 kHz
  python3 blend.py --tight-kick --clear-mids  # regenerate Tight Kick Clear Mids
  python3 blend.py --tight-kick --original-mids  # regenerate the original Tight Kick
  python3 blend.py --modes movie,game    # drier dialogue / game tuning
  python3 blend.py --levels loud         # original loudness-matched chain with dynamics
  python3 blend.py --fit                 # compare two ear-fit variants
  python3 blend.py --speakers laptop     # speaker EQ with a protective bass roll-off
  python3 blend.py --speakers laptop --laptop-sharp  # laptop speaker clarity and tight kick
  python3 blend.py --out ./presets       # write standalone JSON presets to the staging output/ directory

Blend analyzes ASH measurements during generation and writes standalone JSON.
Playback uses native EQ, crossfeed and room effects. Measured ear timing,
diffuse reflections and height cues are approximated by those controls.
Fidelity reserves headroom and uses a stereo-linked oversampling limiter for
exceptional peaks. Loud, balanced, and clean keep the original
compressors, de-esser and bass management appropriate to each mode. Game and
voice default to their original dynamics when explicitly selected.

Use --binaural for a headphone mix rendered by a game, a player, or a spatial
audio service. It preserves the ear channels and accepts optional user EQ.
All modes consume stereo PCM. Object decoding and head tracking belong upstream.

The voicing curves are static measurements or approximations. Room reflections,
ear fit, side-only height coloration and dialogue-band EQ are adjustable effects.
--vocals also affects other centre-panned instruments. --bass 6 removes the
extra sub shelf while keeping the broad bass shelf in immersive music mode.
--no-room keeps the tonal blend and headphone EQ, converts the diffuse-field
correction to the direct-listening target, and applies vocal EQ equally to both
channels. Its ear-fit and room controls have no effect.
Needs Python 3, NumPy and SciPy, plus Git for the initial ASH index download.
"""
import argparse
import copy
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
from pathlib import Path

import numpy as np
from native_eq import (S26_VOCAL_BELLS, compact_universal_eq, eq_peak_bound, fit_ear_balance,
                       fit_native_eq, headphone_eq_bound, shape_headphone_bass)
from native_spatial import spatial_plugins
from scipy.io import wavfile
from scipy.ndimage import minimum_filter1d
from scipy.signal import butter, fftconvolve, firwin, firwin2, hilbert, lfilter, resample_poly, sosfilt, sosfiltfilt

REPO = "https://github.com/ShanonPearce/ASH-Listening-Set"
RAW = "https://raw.githubusercontent.com/ShanonPearce/ASH-Listening-Set/main"
FS = 48000
GRAPH_RATES = (44100, 48000, 88200, 96000, 176400, 192000)
N = 1 << 16                                   # FFT size for filter design
F = np.fft.rfftfreq(N, 1 / FS)
LOGF = np.log(np.maximum(F, 1.0))
CACHE = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "ashbuild"

ROOMS = {  # id: (name, RT60 s)
    "R01": ("Room Calypso, TU Berlin listening room", "0.31"), "R02": ("WDR Control Room 1", "0.24"),
    "R03": ("WDR Control Room 7", "0.27"), "R04": ("Salford listening room", "0.26"),
    "R05": ("Audio Lab, Uni Rostock", "0.44"), "R06": ("Seminar Room, TU Ilmenau", "0.44"),
    "R07": ("Conference Room, TU Ilmenau", "0.40"), "R08": ("Room Spirit, TU Berlin", "0.37-0.54"),
    "R09": ("Adream Laboratory, LAAS-CNRS", "0.41-0.70"), "R10": ("Auditorium 3, TU Berlin", "0.42-0.74"),
    "R11": ("WDR Small Broadcast Studio", "0.39-0.70"), "R12": ("Office, Uni Surrey", "0.35"),
    "R13": ("Classroom, Uni Surrey", "0.36"), "R14": ("Seminar Room, Uni Surrey", "0.40-0.65"),
    "R15": ("Room HU201, TU Ilmenau", "0.38-0.69"), "R16": ("Rehab Room, TU Ilmenau", "0.40"),
    "R17": ("Coupled Rooms, RWTH Aachen", "0.38"), "R18": ("Small Room I (virtual)", "0.40"),
    "R19": ("TV Studio, TU Ilmenau", "0.42-0.59"), "R20": ("Small Room A (virtual)", "0.37"),
    "R21": ("Small Room B (virtual)", "0.38"), "R22": ("Small Room H (virtual)", "0.35"),
    "R23": ("Small Room C (virtual)", "0.37"), "R24": ("Small Room D (virtual)", "0.33"),
    "R25": ("Small Room E (virtual)", "0.37"), "R26": ("Studio A (virtual)", "0.41"),
    "R27": ("Lecture Room (virtual)", "0.46"), "R28": ("Small Room F (virtual)", "0.43"),
    "R29": ("Small Room G (virtual)", "0.43"), "R30": ("Laboratory (virtual)", "0.38"),
    "R31": ("Small Room J (virtual)", "0.43"), "R32": ("ASH Listening Room (virtual)", "0.35"),
    "R33": ("Studio B (virtual)", "0.39"), "R34": ("Small Room K (virtual)", "0.40"),
    "R35": ("Studio C (virtual)", "0.44"),
}

# Measured response summaries and their sources are documented in THIRD_PARTY.md.
DATA = Path(__file__).resolve().parent / "data"
APPLE_CORRECTION = "HpCFs/FIRs_Stereo/Apple/HpCF_Apple_AirPods_Max__Average.wav"
ARCTIS_WIRELESS = "Arctis Nova Pro Wireless"
VOICING_HZ = 20 * 2 ** (np.arange(60) / 6)
VOICINGS = json.loads((DATA / "voicings.json").read_text(encoding="utf-8"))
assert all(len(v) == len(VOICING_HZ) for v in VOICINGS.values())
VOICING_GAPS = {"gsx": (4500.0, 11000.0)}     # keep GSX's character, not its dull 5-10 kHz dip
DEFAULT_MIX = "apple=.3,atmos=.2,sonic=.2,gsx=.1,kef=.12,dts=.08"
ATMOS_MIX = "atmos=.35,apple=.2,sonic=.15,kef=.12,gsx=.1,dts=.08"

# Smoothed +30-degree KEMAR elevation cue for the late side ambience.
ELEV30 = json.loads((DATA / "elevation.json").read_text(encoding="utf-8"))
assert len(ELEV30) == 60

# reflection gains by arrival time after the direct sound (early 2.5-20 ms, mid 20-80 ms, late 80 ms+),
# tail fade-out (ms), how much drier the centre (mid) is than the sides, direct-bass crossover (Hz)
STYLES = {
    "immersive": dict(early=0.3, mid=1.4, late=1.6, tail=(300.0, 650.0), centre=0.75, direct_bass=100.0,
                      neutral_centre=True, warm=True, height=0.35),
    "atmos": dict(early=0.25, mid=1.15, late=1.3, tail=(260.0, 560.0), centre=0.65, direct_bass=110.0,
                  neutral_centre=True, warm=True, height=0.25),
    "room": dict(early=1.0, mid=1.0, late=1.0, tail=None, centre=1.0, direct_bass=0.0),
    "stereo": None,                                     # no room at all
}

# 7.1.4 virtual Atmos speaker bed (driven by decorrelated side signal, so mono/vocals cancel identically):
# (key, highpass Hz, Haas delay ms, (fade_start, fade_end) ms, relative level, air high-shelf dB, L/R all-pass primes)
ATMOS_SPEAKERS = (
    ("side",      220.0,  5.0, (40.0,  80.0), 0.44,  0.0, (19, 41, 73),  (23, 47, 79)),
    ("rear",      260.0, 10.0, (50.0,  95.0), 0.34, -2.0, (37, 61, 97),  (41, 67, 101)),
    ("top_front", 450.0,  7.5, (45.0,  85.0), 0.40,  0.0, (29, 53, 83),  (31, 59, 89)),
    ("top_rear",  550.0, 12.5, (55.0, 100.0), 0.30, -1.5, (43, 71, 103), (47, 73, 107)),
)

# per preset: style, tone scale, space scale, centre vocal lift (offset from --vocals), bass shelf offset
# (from --bass), extra EQ, width, front dynamics, slow leveler after the room (off where a long explosion
# must not leave the next footsteps or lines quieter), KEF-style bass time alignment (off where latency
# matters), optional overrides of the style (movie: dialogue drier, like IAMF's "Direct" profile for dialogue
# against "Ambient" for the rest, plus DTS:X-style dialogue lift)
MODES = {
    "music": dict(style="immersive", tone=1.0, space=1.0, vocals=0.0, bass=0.0, eq=[], width=1.0, dyn="gentle", lev=True,
                  align=True),
    "movie": dict(style="immersive", tone=1.0, space=1.15, vocals=1.5, bass=0.0, eq=[], width=1.0, dyn="gentle",
                  lev=False, align=True, centre=0.6),
    "game": dict(style="immersive", tone=0.5, space=0.6, vocals=-1.5, bass=-3.0,
                 eq=[("PK", 2800.0, 2.0, 1.0)], width=1.0, dyn="game", lev=False, align=False),
    "voice": dict(style="immersive", tone=0.5, space=0.5, vocals=2.5, bass=-5.0, eq=[], width=0.9, dyn="voice",
                  lev=False, align=False),
    "stereo": dict(style="stereo", tone=0.0, space=0.0, vocals=-1.5, bass=0.0, eq=[], width=1.0, dyn="none", lev=True,
                   align=True),
    "room": dict(style="room", tone=1.0, space=1.0, vocals=-1.5, bass=-5.0, eq=[], width=1.0, dyn="gentle", lev=True,
                 align=True),
}

# Labels and gain offsets for the loudness-matched variants. Fidelity sets its gain from the FIR.
LEVELS = {
    "fidelity": ("Fidelity", 0.0),   # fixed headroom, linear signal path up to the protective limiter
    "loud": ("", 0.0),
    "balanced": ("Balanced", -3.0),
    "clean": ("Clean", -9.2),
}

# your Voice preset's processors (EasyEffects settings as saved by your EasyEffects)
VOICE_BLOCKS = json.loads(
    "{\"compressor#1\":{\"attack\":35.0,\"boost-amount\":1.0,\"boost-threshold\":-60.0,\"bypass\":false,\"dry\":-80.01,\"hpf-fre"
    "quency\":150.0,\"hpf-mode\":\"12 dB/oct\",\"input-gain\":0.0,\"input-to-link\":-80.01,\"input-to-sidechain\":-80.01,\"knee"
    "\":-8.0,\"link-to-input\":-80.01,\"link-to-sidechain\":-80.01,\"lpf-frequency\":6000.0,\"lpf-mode\":\"12 dB/oct\",\"makeup"
    "\":0.0,\"mode\":\"Downward\",\"output-gain\":0.0,\"ratio\":1.7,\"release\":300.0,\"release-threshold\":-80.01,\"sidechain\":{"
    "\"lookahead\":3.0,\"mode\":\"RMS\",\"preamp\":0.0,\"reactivity\":80.0,\"source\":\"Middle\",\"stereo-split-source\":\"Left/Righ"
    "t\",\"type\":\"Feed-forward\"},\"sidechain-to-input\":-80.01,\"sidechain-to-link\":-80.01,\"stereo-split\":false,\"thresho"
    "ld\":-22.0,\"wet\":0.0},\"compressor#2\":{\"attack\":100.0,\"boost-amount\":5.999999046325684,\"boost-threshold\":-60.0,\""
    "bypass\":false,\"dry\":0.0,\"hpf-frequency\":100.0,\"hpf-mode\":\"12 dB/oct\",\"input-gain\":0.0,\"input-to-link\":-80.01,\""
    "input-to-sidechain\":-80.01,\"knee\":-12.0,\"link-to-input\":-80.01,\"link-to-sidechain\":-80.01,\"lpf-frequency\":1000"
    "0.0,\"lpf-mode\":\"12 dB/oct\",\"makeup\":0.0,\"mode\":\"Downward\",\"output-gain\":-2.0,\"ratio\":2.35,\"release\":400.0,\"rel"
    "ease-threshold\":-80.01,\"sidechain\":{\"lookahead\":3.0,\"mode\":\"RMS\",\"preamp\":0.0,\"reactivity\":80.0,\"source\":\"Midd"
    "le\",\"stereo-split-source\":\"Left/Right\",\"type\":\"Feed-forward\"},\"sidechain-to-input\":-80.01,\"sidechain-to-link\":"
    "-80.01,\"stereo-split\":false,\"threshold\":-27.0,\"wet\":-6.0},\"deesser#0\":{\"bypass\":false,\"detection\":\"RMS\",\"f1-fr"
    "eq\":8000.0,\"f1-level\":0.0,\"f2-freq\":6800.0,\"f2-level\":4.5,\"f2-q\":4.0,\"input-gain\":0.0,\"laxity\":10,\"makeup\":0.0"
    ",\"mode\":\"Wide\",\"output-gain\":0.0,\"ratio\":1.0,\"sc-listen\":false,\"threshold\":-26.0},\"expander#0\":{\"attack\":45.0,"
    "\"bypass\":false,\"dry\":-80.01,\"hpf-frequency\":120.0,\"hpf-mode\":\"12 dB/oct\",\"input-gain\":0.0,\"input-to-link\":-80."
    "01,\"input-to-sidechain\":-80.01,\"knee\":-6.0,\"link-to-input\":-80.01,\"link-to-sidechain\":-80.01,\"lpf-frequency\":2"
    "0000.0,\"lpf-mode\":\"12 dB/oct\",\"makeup\":0.0,\"mode\":\"Downward\",\"output-gain\":0.0,\"ratio\":1.7999999523162842,\"rel"
    "ease\":250.0,\"release-threshold\":-80.01,\"sidechain\":{\"lookahead\":3.0,\"mode\":\"Peak\",\"preamp\":0.0,\"reactivity\":12"
    "0.0,\"source\":\"Middle\",\"stereo-split-source\":\"Left/Right\",\"type\":\"Internal\"},\"sidechain-to-input\":-80.01,\"sidec"
    "hain-to-link\":-80.01,\"stereo-split\":false,\"threshold\":-50.0,\"wet\":0.0},\"filter#0\":{\"balance\":0.0,\"bypass\":fals"
    "e,\"decramp\":\"Off\",\"equal-mode\":\"IIR\",\"frequency\":18.0,\"gain\":0.0,\"input-gain\":0.0,\"mode\":\"APO (DR)\",\"output-ga"
    "in\":0.0,\"quality\":0.7,\"slope\":\"x4\",\"type\":\"High-pass\",\"width\":4.0},\"level_meter#0\":{\"bypass\":false},\"multiband"
    "_compressor#0\":{\"band0\":{\"attack-threshold\":-30.0,\"attack-time\":150.0,\"boost-amount\":5.999999046325684,\"boost-"
    "threshold\":-72.0,\"compression-mode\":\"Downward\",\"compressor-enable\":true,\"knee\":-6.0,\"makeup\":0.0,\"mute\":false,"
    "\"ratio\":1.0,\"release-threshold\":-80.01,\"release-time\":400.0,\"sidechain-custom-highcut-filter\":true,\"sidechain-"
    "custom-lowcut-filter\":true,\"sidechain-highcut-frequency\":120.0,\"sidechain-lookahead\":3.0,\"sidechain-lowcut-fre"
    "quency\":20.0,\"sidechain-mode\":\"RMS\",\"sidechain-preamp\":0.0,\"sidechain-reactivity\":10.0,\"sidechain-source\":\"Mid"
    "dle\",\"sidechain-type\":\"Internal\",\"solo\":false,\"stereo-split-source\":\"Left/Right\"},\"band1\":{\"attack-threshold\":"
    "-30.0,\"attack-time\":100.0,\"boost-amount\":5.999999046325684,\"boost-threshold\":-72.0,\"compression-mode\":\"Downwar"
    "d\",\"compressor-enable\":true,\"enable-band\":true,\"knee\":-8.0,\"makeup\":0.0,\"mute\":false,\"ratio\":1.100000023841858"
    ",\"release-threshold\":-35.0,\"release-time\":300.0,\"sidechain-custom-highcut-filter\":true,\"sidechain-custom-lowcu"
    "t-filter\":true,\"sidechain-highcut-frequency\":250.0,\"sidechain-lookahead\":3.0,\"sidechain-lowcut-frequency\":120."
    "0,\"sidechain-mode\":\"RMS\",\"sidechain-preamp\":0.0,\"sidechain-reactivity\":10.0,\"sidechain-source\":\"Middle\",\"sidec"
    "hain-type\":\"Internal\",\"solo\":false,\"split-frequency\":120.0,\"stereo-split-source\":\"Left/Right\"},\"band2\":{\"attac"
    "k-threshold\":-30.0,\"attack-time\":30.0,\"boost-amount\":5.999999046325684,\"boost-threshold\":-72.0,\"compression-mo"
    "de\":\"Upward\",\"compressor-enable\":true,\"enable-band\":true,\"knee\":-8.0,\"makeup\":1.5,\"mute\":false,\"ratio\":2.5,\"re"
    "lease-threshold\":-35.0,\"release-time\":400.0,\"sidechain-custom-highcut-filter\":true,\"sidechain-custom-lowcut-fi"
    "lter\":true,\"sidechain-highcut-frequency\":3500.0,\"sidechain-lookahead\":3.0,\"sidechain-lowcut-frequency\":300.0,\""
    "sidechain-mode\":\"RMS\",\"sidechain-preamp\":0.0,\"sidechain-reactivity\":80.0,\"sidechain-source\":\"Middle\",\"sidechai"
    "n-type\":\"Internal\",\"solo\":false,\"split-frequency\":250.0,\"stereo-split-source\":\"Left/Right\"},\"band3\":{\"attack-t"
    "hreshold\":-30.0,\"attack-time\":10.0,\"boost-amount\":5.999999046325684,\"boost-threshold\":-72.0,\"compression-mode\""
    ":\"Downward\",\"compressor-enable\":true,\"enable-band\":true,\"knee\":-3.999999761581421,\"makeup\":0.0,\"mute\":false,\"r"
    "atio\":1.100000023841858,\"release-threshold\":-80.01,\"release-time\":80.0,\"sidechain-custom-highcut-filter\":true,"
    "\"sidechain-custom-lowcut-filter\":true,\"sidechain-highcut-frequency\":8000.0,\"sidechain-lookahead\":3.0,\"sidechai"
    "n-lowcut-frequency\":3500.0,\"sidechain-mode\":\"RMS\",\"sidechain-preamp\":0.0,\"sidechain-reactivity\":80.0,\"sidechai"
    "n-source\":\"Middle\",\"sidechain-type\":\"Internal\",\"solo\":false,\"split-frequency\":3500.0,\"stereo-split-source\":\"Le"
    "ft/Right\"},\"band4\":{\"attack-threshold\":-34.0,\"attack-time\":8.0,\"boost-amount\":5.999999046325684,\"boost-thresho"
    "ld\":-72.0,\"compression-mode\":\"Downward\",\"compressor-enable\":true,\"enable-band\":true,\"knee\":-3.999999761581421,"
    "\"makeup\":0.0,\"mute\":false,\"ratio\":1.100000023841858,\"release-threshold\":-80.01,\"release-time\":60.0,\"sidechain-"
    "custom-highcut-filter\":true,\"sidechain-custom-lowcut-filter\":true,\"sidechain-highcut-frequency\":20000.0,\"sidec"
    "hain-lookahead\":3.0,\"sidechain-lowcut-frequency\":8000.0,\"sidechain-mode\":\"Peak\",\"sidechain-preamp\":0.0,\"sidech"
    "ain-reactivity\":80.0,\"sidechain-source\":\"Middle\",\"sidechain-type\":\"Internal\",\"solo\":false,\"split-frequency\":80"
    "00.0,\"stereo-split-source\":\"Left/Right\"},\"band5\":{\"attack-threshold\":-30.0,\"attack-time\":50.0,\"boost-amount\":5"
    ".999999046325684,\"boost-threshold\":-72.0,\"compression-mode\":\"Downward\",\"compressor-enable\":true,\"enable-band\":"
    "false,\"knee\":-6.0,\"makeup\":0.0,\"mute\":false,\"ratio\":1.0,\"release-threshold\":-80.01,\"release-time\":200.0,\"sidec"
    "hain-custom-highcut-filter\":true,\"sidechain-custom-lowcut-filter\":true,\"sidechain-highcut-frequency\":8000.0,\"s"
    "idechain-lookahead\":3.0,\"sidechain-lowcut-frequency\":6000.0,\"sidechain-mode\":\"RMS\",\"sidechain-preamp\":0.0,\"sid"
    "echain-reactivity\":80.0,\"sidechain-source\":\"Middle\",\"sidechain-type\":\"Internal\",\"solo\":false,\"split-frequency\""
    ":20000.0,\"stereo-split-source\":\"Left/Right\"},\"band6\":{\"attack-threshold\":-30.0,\"attack-time\":50.0,\"boost-amoun"
    "t\":5.999999046325684,\"boost-threshold\":-72.0,\"compression-mode\":\"Downward\",\"compressor-enable\":true,\"enable-ba"
    "nd\":false,\"knee\":-6.0,\"makeup\":0.0,\"mute\":false,\"ratio\":1.0,\"release-threshold\":-80.01,\"release-time\":200.0,\"s"
    "idechain-custom-highcut-filter\":true,\"sidechain-custom-lowcut-filter\":true,\"sidechain-highcut-frequency\":10500"
    ".0,\"sidechain-lookahead\":3.0,\"sidechain-lowcut-frequency\":8000.0,\"sidechain-mode\":\"RMS\",\"sidechain-preamp\":0.0"
    ",\"sidechain-reactivity\":80.0,\"sidechain-source\":\"Middle\",\"sidechain-type\":\"Internal\",\"solo\":false,\"split-frequ"
    "ency\":8000.0,\"stereo-split-source\":\"Left/Right\"},\"band7\":{\"attack-threshold\":-50.0,\"attack-time\":50.0,\"boost-a"
    "mount\":5.999999046325684,\"boost-threshold\":-72.0,\"compression-mode\":\"Downward\",\"compressor-enable\":true,\"enabl"
    "e-band\":false,\"knee\":-6.0,\"makeup\":0.0,\"mute\":false,\"ratio\":1.0,\"release-threshold\":-80.01,\"release-time\":200."
    "0,\"sidechain-custom-highcut-filter\":true,\"sidechain-custom-lowcut-filter\":true,\"sidechain-highcut-frequency\":2"
    "0000.0,\"sidechain-lookahead\":3.0,\"sidechain-lowcut-frequency\":10500.0,\"sidechain-mode\":\"RMS\",\"sidechain-preamp"
    "\":0.0,\"sidechain-reactivity\":80.0,\"sidechain-source\":\"Middle\",\"sidechain-type\":\"Internal\",\"solo\":false,\"split-"
    "frequency\":10500.0,\"stereo-split-source\":\"Left/Right\"},\"bypass\":false,\"compressor-mode\":\"Modern\",\"dry\":0.0,\"en"
    "velope-boost\":\"None\",\"input-gain\":0.0,\"input-to-link\":-80.01,\"input-to-sidechain\":-80.01,\"link-to-input\":-80.0"
    "1,\"link-to-sidechain\":-80.01,\"output-gain\":0.0,\"sidechain-to-input\":-80.01,\"sidechain-to-link\":-80.01,\"stereo-"
    "split\":false,\"wet\":-6.0}}"
)

IEM_WORDS = re.compile(
    r"airpods(?!.*max)|buds|earpods|earbud|in-ear|\biem|true.?wireless|\btws\b|wf-|\bie[_ ]?\d|\ber\d|"
    r"\bse\d{3}|fit.pro|powerbeats|urbeats|ibeats|beats.flex|ear.\(\d\)|^(kz|cca|trn|truthear|7hz|tin.hifi|"
    r"blon|tanchjim|kiwi.ears|simgot|letshuoer|tangzu|thieaudio|dunu|campfire|64.audio|etymotic|tripowin|"
    r"qdc|softears|empire.ears|unique.melody)\b", re.I)


# ---------------------------------------------------------------- ASH data
def index():
    cache = CACHE / "files.txt"
    if cache.is_file():
        return cache.read_text(encoding="utf-8").splitlines()
    print("fetching the ASH file list (once)...", file=sys.stderr)
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["git", "clone", "-q", "--depth", "1", "--filter=blob:none", "--no-checkout", REPO, tmp],
                       check=True)
        out = subprocess.run(["git", "-c", "core.quotePath=false", "-C", tmp, "ls-tree", "-r", "HEAD", "--name-only"],
                             check=True, capture_output=True, text=True, encoding="utf-8").stdout
    CACHE.mkdir(parents=True, exist_ok=True)
    cache.write_text(out, encoding="utf-8")
    return out.splitlines()


def room_files(files):
    rx = re.compile(r"BRIRs/(R\d+)/BRIR_\1_(C\d+)_True_Stereo\.wav$")
    rooms = {}
    for p in files:
        m = rx.match(p)
        if m:
            rooms.setdefault(m[1], {})[m[2]] = p
    return rooms


def direction_paths(room, head, angle, elev=0):
    return [f"BRIRs/{room}/BRIR_{room}_{head}_E{elev}_A{s}.wav" for s in (-angle, angle)]


def load_direction_pair(paths):
    """Two binaural measurements on a shared time axis, in LL/LR/RL/RR order."""
    pair = [to48(*fetch(path)) for path in paths]
    if any(h.shape[1] != 2 for h in pair):
        raise SystemExit("expected two ear channels in each directional ASH measurement")
    n = max(map(len, pair))
    return np.column_stack([np.pad(h, ((0, n - len(h)), (0, 0))) for h in pair])


def surround_pair(files, room, head):
    for angle in (135, 120, 150, 110, 90):
        paths = direction_paths(room, head, angle)
        if all(path in files for path in paths):
            print(f"  surround reflections: measured {room}/{head} at ±{angle}°")
            return load_direction_pair(paths)
    raise SystemExit(f"{room}/{head} has no measured lateral or rear pair. Choose another room/head "
                     "for --surround (R01/C1 has ±135°).")


def atmos_layout(files, room, head):
    """Load a 7.1.4 virtual Dolby Atmos speaker bed (Center, Side, Rear, Top Front, Top Rear) for room/head."""
    file_set = set(files)
    layout = {}
    desc = []

    c_path = f"BRIRs/{room}/BRIR_{room}_{head}_E0_A0.wav"
    if c_path in file_set:
        layout["center"] = to48(*fetch(c_path))
        desc.append("C 0°")
    else:
        layout["center"] = None

    def pick_pair(candidates):
        for elev, angle in candidates:
            paths = direction_paths(room, head, angle, elev)
            if all(p in file_set for p in paths):
                return elev, angle, load_direction_pair(paths)
        return None

    side = pick_pair([(0, 105), (0, 90), (0, 110), (0, 120)])
    if side:
        layout["side"] = side[2]
        desc.append(f"Side ±{side[1]}°")

    rear = pick_pair([(0, 135), (0, 150), (0, 120)])
    if rear:
        layout["rear"] = rear[2]
        desc.append(f"Rear ±{rear[1]}°")

    top_front = pick_pair([(45, 45), (45, 30), (30, 45), (30, 30)])
    if top_front:
        layout["top_front"] = top_front[2]
        desc.append(f"TopF ±{top_front[1]}° E+{top_front[0]}°")
    else:
        fb = pick_pair([(0, 45), (0, 30)])
        if fb:
            h_el = minphase(table_db(VOICING_HZ, ELEV30), 4096)
            layout["top_front"] = np.column_stack([fftconvolve(fb[2][:, i], h_el)[:len(fb[2])] for i in range(4)])
            desc.append(f"TopF ±{fb[1]}° (KEMAR +30°)")

    top_rear = pick_pair([(45, 135), (30, 135), (45, 120), (30, 120)])
    if top_rear:
        layout["top_rear"] = top_rear[2]
        desc.append(f"TopR ±{top_rear[1]}° E+{top_rear[0]}°")
    elif "rear" in layout:
        h_el = minphase(table_db(VOICING_HZ, ELEV30), 4096)
        layout["top_rear"] = np.column_stack([fftconvolve(layout["rear"][:, i], h_el)[:len(layout["rear"])] for i in range(4)])
        desc.append("TopR (KEMAR +30°)")

    if not any(k in layout for k in ("side", "rear", "top_front", "top_rear")):
        raise SystemExit(f"{room}/{head} has no surround or height measurements for --atmos (R32/C1 has full 7.1.4).")
    print(f"  7.1.4 Atmos bed ({room}/{head}): " + ", ".join(desc))
    return layout


def hp_models(files):
    models = {}
    for p in files:
        if p.startswith("HpCFs/FIRs_Stereo/") and p.endswith(".wav"):
            stem = Path(p).stem.removeprefix("HpCF_")
            base, _, sample = stem.partition("__")
            models.setdefault(base, {})[sample or "-"] = p
    return models


def pretty(base):
    return base.replace("_", " ")


def pick_hp(models, query, *, allow_missing=False):
    q = query.lower().replace("_", " ").split()
    qj = "".join(q)
    hits = [b for b in models if all(w in pretty(b).lower() for w in q) or qj in pretty(b).lower().replace(" ", "")]
    if not hits:
        if allow_missing:
            return None, None
        raise SystemExit(f"'{query}' isn't in the ASH database. try --find-hp with fewer words, or make a "
                         "diffuse-field EQ for it on autoeq.app and pass that file with --eq")
    exact = [b for b in hits if qj in (pretty(b).lower().replace(" ", ""),
                                       pretty(b).lower().split(" ", 1)[-1].replace(" ", ""))]
    if len(exact) == 1:
        hits = exact
    if len(hits) > 1:
        print(f"'{query}' matches {len(hits)} models, be more specific:", file=sys.stderr)
        for b in sorted(hits)[:40]:
            print("  " + pretty(b), file=sys.stderr)
        raise SystemExit(1)
    s = models[hits[0]]
    return hits[0], s.get("Average") or s.get("-") or s[sorted(s)[0]]


def headphone_profile(query, eq=None, models=None):
    """Resolve the measurement separately from the user-facing preset name."""
    query = (query or "").strip()
    if not query or query.casefold() == "none":
        return "Universal", None, None
    if Path(query).name != query or query in (".", ".."):
        raise SystemExit("Use a headphone model name without path separators.")
    key = re.sub(r"[\s_-]+", "", query.casefold())
    if key.removeprefix("apple") in ("airpodsmax", "airpodsmax2"):
        return ("AirPods Max 2" if key.endswith("2") else "AirPods Max"), APPLE_CORRECTION, None
    if models is None:
        models = hp_models(index())
    base, path = pick_hp(models, query, allow_missing=True)
    if base:
        return pretty(base), path, None
    if key.removeprefix("steelseries") == "arctisnovaprowireless":
        _, path = pick_hp(models, "SteelSeries Arctis Nova Pro")
        delta = DATA.parent / (ARCTIS_WIRELESS + ".txt")
        # The two bundled Wireless EQs already contain the wired-to-wireless
        # GraphicEQ. A separate user EQ still layers on top of the correct model.
        if eq and arctis_graphic_eq(eq) == arctis_graphic_eq(delta):
            delta = None
        return "SteelSeries " + ARCTIS_WIRELESS, path, delta
    print(f"No stored measurement for '{query}'. Auto-tuning "
          + ("from your EQ file." if eq else "from the uncalibrated response."), file=sys.stderr)
    return query + (", custom EQ" if eq else ", uncalibrated"), None, None


def arctis_graphic_eq(path):
    return next((line.casefold() for line in eq_lines(path)
                 if line.casefold().startswith("graphiceq:")), None)


def headphone_correction(path):
    sr, h = fetch(path)
    return [tame(mag_db(h[:, e % h.shape[1]], sr)) for e in (0, 1)]


def bass_target(a, mode="music"):
    target = 3.0 if mode == "voice" else 5.0
    # The published Bass variant is an intentional bass voicing on top of
    # the same correction. An arbitrary calibration filename has no effect.
    if mode != "voice" and a.eq and eq_lines(a.eq) == eq_lines(DATA.parent / (ARCTIS_WIRELESS + " Bass.txt")):
        return 7.0
    return target


def read_ir_wav(source, label):
    sr, x = wavfile.read(source)
    if sr <= 0 or x.size == 0 or x.ndim not in (1, 2):
        raise ValueError(f"{label}: empty or invalid impulse response")
    kind, bits = x.dtype.kind, x.dtype.itemsize * 8
    x = x.astype(np.float64)
    if kind in ("i", "u"):
        # scipy left-justifies 24-bit PCM in int32. In unsigned PCM, silence is the midpoint.
        x /= 2.0 ** (bits - 1)
        if kind == "u":
            x -= 1.0
    if not np.isfinite(x).all() or not np.any(x):
        raise ValueError(f"{label}: impulse response contains nonfinite values or only silence")
    return sr, (x[:, None] if x.ndim == 1 else x)


def fetch(path):
    cache = CACHE / "files" / path
    if cache.is_file():
        try:
            return read_ir_wav(cache, path)
        except (ValueError, EOFError):
            print(f"fetching a fresh copy of invalid cached IR {path}", file=sys.stderr)
    cache.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=cache.parent, delete=False) as tmp:
        pending = Path(tmp.name)
    try:
        with urllib.request.urlopen(f"{RAW}/{urllib.parse.quote(path)}", timeout=60) as response:
            pending.write_bytes(response.read())
        result = read_ir_wav(pending, path)
        pending.replace(cache)
        return result
    finally:
        pending.unlink(missing_ok=True)


def to48(sr, x):
    """Convert discrete impulse responses, preserving their passband gain and relative path delays."""
    from scipy.signal import upfirdn

    # Give every input rate exactly 2 ms of leading guard in output samples. This
    # retains edge impulses and keeps separately measured L/R files on the same clock.
    delay = FS // 500
    if sr == FS:
        return np.pad(x, [(delay, 0)] + [(0, 0)] * (x.ndim - 1))
    g = np.gcd(FS, sr)
    up, down = FS // g, sr // g
    half = delay * down
    lowpass = firwin(2 * half + 1, 1 / max(up, down), window=("kaiser", 10.0))
    # After zero insertion the tap sum is unchanged. Compensate for decimation
    # so a unit FIR retains unity passband gain at the new sample rate.
    return upfirdn(lowpass * down, x, up, down, axis=0)


# ---------------------------------------------------------------- filter design (all on the F grid, dB)
def mag_db(h, sr):
    n = max(N, 1 << (len(h) - 1).bit_length())
    H = np.abs(np.fft.rfft(h, n))
    return np.interp(F, np.fft.rfftfreq(n, 1 / sr), 20 * np.log10(np.maximum(H, 1e-9)))


def table_db(hz, db):
    return np.interp(LOGF, np.log(hz), db)


def log_window(lo_a, lo_b, hi_a, hi_b):
    """1 between lo_b and hi_a, raised-cosine ramps in log frequency from lo_a and to hi_b"""
    up = np.clip((LOGF - np.log(lo_a)) / (np.log(lo_b) - np.log(lo_a)), 0, 1)
    dn = np.clip((np.log(hi_b) - LOGF) / (np.log(hi_b) - np.log(hi_a)), 0, 1)
    return (0.5 - 0.5 * np.cos(np.pi * up)) * (0.5 - 0.5 * np.cos(np.pi * dn))


def biquad_db(kind, fc, gain=0.0, q=0.7071):
    """RBJ Audio EQ Cookbook magnitude response on the 48 kHz design grid."""
    w0 = 2 * np.pi * fc / FS
    cw, sw, A = np.cos(w0), np.sin(w0), 10 ** (gain / 40)
    al = sw / (2 * q)
    sa = 2 * np.sqrt(A) * al
    if kind == "PK":
        b, a = [1 + al * A, -2 * cw, 1 - al * A], [1 + al / A, -2 * cw, 1 - al / A]
    elif kind == "LS":
        b = [A * ((A + 1) - (A - 1) * cw + sa), 2 * A * ((A - 1) - (A + 1) * cw), A * ((A + 1) - (A - 1) * cw - sa)]
        a = [(A + 1) + (A - 1) * cw + sa, -2 * ((A - 1) + (A + 1) * cw), (A + 1) + (A - 1) * cw - sa]
    elif kind == "HS":
        b = [A * ((A + 1) + (A - 1) * cw + sa), -2 * A * ((A - 1) + (A + 1) * cw), A * ((A + 1) + (A - 1) * cw - sa)]
        a = [(A + 1) - (A - 1) * cw + sa, 2 * ((A - 1) - (A + 1) * cw), (A + 1) - (A - 1) * cw - sa]
    elif kind == "LP":
        b, a = [(1 - cw) / 2, 1 - cw, (1 - cw) / 2], [1 + al, -2 * cw, 1 - al]
    elif kind == "HP":
        b, a = [(1 + cw) / 2, -(1 + cw), (1 + cw) / 2], [1 + al, -2 * cw, 1 - al]
    elif kind == "NO":
        b, a = [1, -2 * cw, 1], [1 + al, -2 * cw, 1 - al]
    elif kind == "BP":
        b, a = [al, 0, -al], [1 + al, -2 * cw, 1 - al]
    else:
        raise ValueError(f"unsupported biquad {kind}")
    z = np.exp(-2j * np.pi * F / FS)
    H = (b[0] + b[1] * z + b[2] * z * z) / (a[0] + a[1] * z + a[2] * z * z)
    return 20 * np.log10(np.maximum(np.abs(H), 1e-3))


_EQ_NUMBER = r"[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?"


def apo_filter_db(spec):
    """Magnitude of a single enabled APO/REW biquad. Shelf Fc can be a center or a corner."""
    fields = re.fullmatch(r"([a-z]+)\s*(.*)", spec.strip(), flags=re.I)
    if not fields:
        raise ValueError("expected a filter type after ON")
    label, params = fields[1].upper(), fields[2].replace(",", ".")
    kind = {"PEQ": "PK", "MODAL": "PK", "LSC": "LS", "LSQ": "LS", "HSC": "HS", "HSQ": "HS",
            "LPQ": "LP", "HPQ": "HP"}.get(label, label)
    if kind not in ("PK", "LS", "HS", "LP", "HP", "BP", "NO"):
        raise ValueError(f"unsupported active filter {label} in a magnitude EQ")

    def field(token, unit=""):
        match = re.search(rf"\b{token}\s*({_EQ_NUMBER})\s*{unit}(?=\s|$)", params, flags=re.I)
        if match:
            value = float(match[1])
            if not np.isfinite(value):
                raise ValueError(f"nonfinite {token}")
            return value
        if re.search(rf"\b{token}\b", params, flags=re.I):
            raise ValueError(f"invalid {token}")
        return None

    freq = re.search(rf"\bFc\s*({_EQ_NUMBER})\s*(k?)hz\b", params, flags=re.I)
    if not freq:
        raise ValueError("expected Fc in Hz")
    fc = float(freq[1]) * (1000 if freq[2] else 1)
    if not 0 < fc < FS / 2:
        raise ValueError(f"Fc must be between 0 and {FS // 2} Hz")
    gain = field("Gain", "(?:dB)?")
    q = field("Q")
    bw = field(r"BW\s+Oct")
    slope_match = re.match(rf"({_EQ_NUMBER})\s*dB\b", params, flags=re.I)
    slope = float(slope_match[1]) if slope_match else None
    if slope is None and re.match(r"\S+\s*dB\b", params, flags=re.I):
        raise ValueError("invalid shelf slope")
    if slope is not None and not np.isfinite(slope):
        raise ValueError("nonfinite shelf slope")
    if any(v is not None and v <= 0 for v in (q, bw, slope)):
        raise ValueError("Q, bandwidth and shelf slope must be positive")
    if sum(v is not None for v in (q, bw, slope)) > 1:
        raise ValueError("specify only one of Q, bandwidth or shelf slope")
    if kind in ("PK", "LS", "HS") and gain is None:
        raise ValueError(f"{label} needs a gain in dB")
    if kind in ("LS", "HS"):
        if bw is not None:
            raise ValueError("a shelf takes Q or a slope in dB/octave")
        # Equalizer APO's unsuffixed, parameterless shelf uses RBJ S=0.9 at the center.
        # An explicit slope is specified in dB/octave, with 12 corresponding to S=1.
        A = 10.0 ** (gain / 40)
        corner = label in ("LS", "HS") and (slope is not None or q is not None)
        if q is None:
            inv_s = 12 / slope if slope is not None else 1 / 0.9
            q = 1 / np.sqrt((A + 1 / A) * (inv_s - 1) + 2)
        else:
            inv_s = (1 / q**2 - 2) / (A + 1 / A) + 1
        if corner:
            factor = 10.0 ** (abs(gain) * inv_s / 80)
            fc = fc * factor if kind == "LS" else fc / factor
            if not 0 < fc < FS / 2:
                raise ValueError("shelf center falls outside the 48 kHz design band")
    else:
        if slope is not None:
            raise ValueError("a slope in dB/octave is only valid for a shelf")
        if bw is not None:
            w0 = 2 * np.pi * fc / FS
            q = 1 / (2 * np.sinh(np.log(2) / 2 * bw * w0 / np.sin(w0)))
        if kind == "PK" and q is None:
            raise ValueError(f"{label} needs Q or BW Oct")
        if q is None:
            q = 30.0 if kind == "NO" else np.sqrt(0.5)
    return biquad_db(kind, fc, gain or 0.0, q)


def read_eq_lines(path):
    try:
        raw = Path(path).expanduser().read_bytes()
    except OSError as error:
        raise SystemExit(f"Cannot read EQ file: {error}") from None
    encoding = "utf-16" if raw.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8-sig"
    return [line.partition("#")[0].strip() for line in raw.decode(encoding, errors="replace").splitlines()]


def eq_lines(path):
    return [line for line in read_eq_lines(path) if line]


def eq_file_db(path):
    """Import common EQ from an APO, AutoEq or REW text export. Overall gain is calibrated separately."""
    db, used = np.zeros(len(F)), 0
    for line_no, line in enumerate(read_eq_lines(path), 1):
        key, sep, value = line.partition(":")
        if not sep:
            continue
        key, value = key.strip().lower(), value.strip()
        try:
            if key == "graphiceq":
                points = sorted(tuple(map(float, p.split())) for p in value.split(";") if p.strip())
                if not points or any(len(p) != 2 for p in points):
                    raise ValueError("GraphicEQ needs frequency/gain pairs")
                hz, levels = np.asarray(points).T
                if not np.isfinite(points).all() or hz[0] <= 0 or np.any(np.diff(hz) <= 0):
                    raise ValueError("GraphicEQ needs finite gains and distinct positive frequencies")
                db += np.interp(LOGF, np.log(hz), levels)
            elif re.fullmatch(r"filter\s*\d*", key):
                if re.match(r"off\b|on\s+none\b", value, flags=re.I):
                    continue
                enabled = re.fullmatch(r"on\s+(.+)", value, flags=re.I)
                if not enabled:
                    raise ValueError("expected ON or OFF")
                with np.errstate(over="raise", invalid="raise", divide="raise"):
                    db += apo_filter_db(enabled[1])
            elif key in ("channel", "include", "convolution", "copy", "delay", "if", "device", "stage"):
                if key == "channel" and set(value.lower().split()) in ({"all"}, {"l", "r"}, {"1", "2"}):
                    continue
                raise ValueError(f"export a standalone, shared stereo EQ without '{key}'")
            else:
                continue  # Preamp is set at calibration. REW exports also include descriptive headers.
            if not np.isfinite(db).all():
                raise ValueError("filter produces a nonfinite response")
            used += 1
        except (ValueError, ArithmeticError) as exc:
            raise SystemExit(f"{path}:{line_no}: {exc}") from None
    if not used:
        raise SystemExit(f"no active magnitude filters found in {path}")
    return db


def smooth_oct(p, frac=3):
    """power average over +-1/(2 frac) octave on the linear FFT grid"""
    cs = np.concatenate([[0.0], np.cumsum(p)])
    k = np.arange(len(p))
    lo = np.clip(np.searchsorted(F, F * 2 ** (-0.5 / frac)), 0, len(p) - 1)
    hi = np.clip(np.searchsorted(F, F * 2 ** (0.5 / frac), side="right"), 1, len(p))
    hi = np.maximum(hi, np.minimum(k + 1, len(p)))
    lo = np.minimum(lo, hi - 1)
    return (cs[hi] - cs[lo]) / (hi - lo)


def tame(db):
    """headphone correction: 1/6-octave smoothed above ~2 kHz and 1/3-octave above ~6 kHz (fine detail up
    there depends on fit, and ripples read as grain), boosts capped at +6 dB"""
    p = 10 ** (db / 10)
    s6 = 10 * np.log10(smooth_oct(p, 6) + 1e-30)
    s3 = 10 * np.log10(smooth_oct(p, 3) + 1e-30)
    w6 = np.clip((LOGF - np.log(1500)) / (np.log(2500) - np.log(1500)), 0, 1)
    w3 = np.clip((LOGF - np.log(5000)) / (np.log(7000) - np.log(5000)), 0, 1)
    return np.minimum((1 - w6) * db + w6 * ((1 - w3) * s6 + w3 * s3), 6.0)


def minphase(db, taps=16384, xp=np):
    """minimum-phase FIR with magnitude db (on F)"""
    db = xp.asarray(db)
    c = xp.fft.irfft(xp.clip(db, -60, 30) / 20 * np.log(10), N)
    fold = xp.zeros(N)
    fold[0], fold[N // 2] = c[0], c[N // 2]
    fold[1:N // 2] = 2 * c[1:N // 2]
    h = xp.fft.irfft(xp.exp(xp.fft.rfft(fold)), N)[:taps]
    m = taps // 16
    h[-m:] *= 0.5 + 0.5 * xp.cos(np.pi * xp.arange(m) / m)
    return h if xp is np else xp.asnumpy(h)


def bass_db(amount):
    """105 Hz body shelf, additional sub-bass below 65 Hz, and an 18 Hz rumble filter."""
    body = float(np.clip(amount, -6.0, 6.0))
    sub = max(amount - 6.0, 0.0)
    return biquad_db("LS", 105.0, body, 0.7071) + biquad_db("LS", 65.0, sub, 0.7071) + biquad_db("HP", 18.0, 0, 0.7071)


def tone_db(mix):
    """weighted voicing mix, clamped to +-3 dB, with the 1.5-5 kHz presence dip held to -1 dB"""
    t = np.zeros(len(F))
    for k, w in mix.items():
        v = table_db(VOICING_HZ, VOICINGS[k])
        if k in VOICING_GAPS:
            lo, hi = VOICING_GAPS[k]
            v = v * (1 - log_window(lo / 1.26, lo, hi, hi * 1.26))
        t += w * v
    t = np.clip(t, -3.0, 3.0)
    return t + log_window(1000, 1500, 5000, 7000) * np.maximum(0.0, -1.0 - t)


# ---------------------------------------------------------------- kernel building
GRID = 20 * 2 ** (np.arange(121) / 12)            # 1/12 octave, 20 Hz .. 20.5 kHz
NG = 1 << 17
FG = np.fft.rfftfreq(NG, 1 / FS)


def fdw(x, cycles=8.0, tmin=0.003, tmax=0.5):
    """perceived spectrum (power, 1/12-oct grid): window = 8 cycles per frequency (>= 3 ms) from the
    first arrival, so bass sees the room build-up and treble only the direct sound + earliest echoes"""
    x = x[:, None] if x.ndim == 1 else x
    if not np.any(x):
        return np.zeros_like(GRID)
    arrival = onset(x)
    a = max(arrival - FS // 1000, 0)
    lead = arrival - a
    tmax = min(tmax, (len(x) - arrival) / FS)
    Ts = np.geomspace(tmin, max(tmax, tmin * 1.01), 16)
    specs = []
    for T in Ts:
        duration = max(1, int(np.ceil(T * FS)))
        n = min(lead + duration, len(x) - a)
        fade = max(1, int(0.3 * duration))
        phase = np.clip((np.arange(n) - (lead + duration - fade)) / fade, 0, 1)
        w = 0.5 + 0.5 * np.cos(np.pi * phase)
        specs.append(np.interp(GRID, FG, np.mean(np.abs(np.fft.rfft(x[a:a + n] * w[:, None], NG, axis=0)) ** 2, 1)))
    specs = np.log(np.array(specs) + 1e-30)
    want = np.log(np.clip(cycles / GRID, tmin, Ts[-1]))
    li = np.log(Ts)
    k = np.clip(np.searchsorted(li, want) - 1, 0, len(Ts) - 2)
    t = (want - li[k]) / (li[k + 1] - li[k])
    j = np.arange(len(GRID))
    return np.exp((1 - t) * specs[k, j] + t * specs[k + 1, j])


def smooth_grid_db(p, frac=3):
    """dB of a power spectrum on GRID, averaged over 1/frac octave"""
    half = 12 / frac / 2
    idx = np.arange(len(GRID))
    return np.array([10 * np.log10(np.mean(p[np.abs(idx - i) <= half]) + 1e-30) for i in idx])


def grid_to_f(db):
    return np.interp(LOGF, np.log(GRID), db)


def onset(K):
    env = np.abs(K) if K.ndim == 1 else np.max(np.abs(K), axis=1)
    hits = np.flatnonzero(env > 0.1 * np.max(env, initial=0.0))
    return int(hits[0]) if hits.size else 0


def band_rms(h, lo, hi):
    H = np.abs(np.fft.rfft(h, 1 << 18, axis=0))
    f = np.fft.rfftfreq(1 << 18, 1 / FS)
    return float(np.sqrt(np.mean(H[(f >= lo) & (f <= hi)] ** 2)))


def time_gain(n, t0, st, scale):
    """Gain on the reflection branch, relative to the direct arrival."""
    t = (np.arange(n) - t0) / FS * 1000.0
    g = scale * np.interp(t, [19.0, 21.0, 77.0, 83.0],
                          [st["early"], st["mid"], st["mid"], st["late"]])
    if st["tail"]:
        a = np.clip((t - st["tail"][0]) / (st["tail"][1] - st["tail"][0]), 0, 1)
        g *= 0.5 + 0.5 * np.cos(np.pi * a)
    return g


def direct_window(ms):
    """Direct/reflection crossover from 2 to 3 ms after the measured arrival."""
    return 0.5 + 0.5 * np.cos(np.pi * np.clip(ms - 2.0, 0, 1))


def shape(B, st, scale, height=0.0):
    """direct sound untouched; reflections scaled by arrival time and, in immersive style, made warm and
    tight (-4 dB high shelf from 4 kHz, 120 Hz high-pass) so the ambience blooms instead of splashing.
    height > 0: the ambience after 20 ms also gets that much of the +30 deg elevation cue (Auro-style)"""
    t0 = onset(B)
    t = (np.arange(len(B)) - t0) / FS * 1000.0
    d = direct_window(t)
    g = time_gain(len(B), t0, st, scale)
    R = B * ((1 - d) * g)[:, None]
    db = np.zeros(len(F))
    if st.get("warm"):
        db = biquad_db("HS", 4000.0, -4.0, 0.6) + biquad_db("HP", 120.0, 0, 0.6)
    if np.any(db):
        h = minphase(db, 4096)
        R = np.stack([fftconvolve(R[:, i], h)[:len(B)] for i in range(B.shape[1])], 1)
    if height:
        late = np.interp(t, [15.0, 25.0], [0.0, 1.0])[:, None]
        h = minphase(height * table_db(VOICING_HZ, ELEV30), 4096)
        Rl = R * late
        R = R - Rl + np.stack([fftconvolve(Rl[:, i], h)[:len(B)] for i in range(B.shape[1])], 1)
    return B * d[:, None] + R


def render(B, st, space, width, vocals_db, center=None, center_mix=0.0):
    """mid/side through the room: the centre (mid) gets drier reflections and the vocal lift, the sides
    (side) keep the ambience; folded back into one true-stereo kernel [LL, LR, RL, RR]. In immersive
    style the centre and the sides are also corrected to the timbre of a single source, removing the
    two-loudspeaker comb (about -5 dB at 1.6-2 kHz and +5 dB at 3-4 kHz on anything panned centre).
    When a measured 0 deg center BRIR is provided, blend it into mid for a discrete Atmos center."""
    Bm = shape(B, st, space * st["centre"])
    Bs = shape(B, st, space, height=st.get("height", 0.0))
    mL, mR = Bm[:, 0] + Bm[:, 2], Bm[:, 1] + Bm[:, 3]
    if center is not None and center_mix > 0.0:
        Bc = shape(center, st, space * st["centre"])
        shift = onset(Bm) - onset(Bc)
        if shift > 0:
            Bc = np.pad(Bc, ((shift, 0), (0, 0)))
        elif shift < 0:
            Bc = Bc[-shift:]
        n_c = max(len(mL), len(Bc))
        mL = np.pad(mL, (0, n_c - len(mL)))
        mR = np.pad(mR, (0, n_c - len(mR)))
        Bc = np.pad(Bc, ((0, n_c - len(Bc)), (0, 0)))
        ref_rms = band_rms(np.stack([mL, mR], 1), 400, 1000)
        c_rms = band_rms(Bc, 400, 1000)
        if c_rms > 1e-12 and ref_rms > 1e-12:
            gain = ref_rms / c_rms
            if np.sum((mL + mR) * (Bc[:, 0] + Bc[:, 1])) < 0:
                gain = -gain
            cm = float(np.clip(center_mix, 0.0, 1.0))
            mL = (1.0 - cm) * mL + cm * gain * Bc[:, 0]
            mR = (1.0 - cm) * mR + cm * gain * Bc[:, 1]
    sL, sR = Bs[:, 0] - Bs[:, 2], Bs[:, 1] - Bs[:, 3]
    eq_m, eq_s = np.zeros(len(F)), np.zeros(len(F))
    if st.get("neutral_centre"):
        band = np.interp(np.log(GRID), np.log([200, 300, 10000, 14000]), [0, 1, 1, 0])
        single_m = smooth_grid_db(fdw(Bm) * 2)         # |ipsi|^2 + |contra|^2: one speaker, no interference
        cm = smooth_grid_db(fdw(np.stack([mL, mR], 1)))
        eq_m = grid_to_f(np.clip(single_m - cm, -6, 6) * band)
        if width and (np.any(sL) or np.any(sR)):
            single_s = smooth_grid_db(fdw(Bs) * 2)
            cs = smooth_grid_db(fdw(np.stack([sL, sR], 1)))
            eq_s = grid_to_f(np.clip(single_s - cs, -6, 6) * band)
    sL, sR = width * sL, width * sR
    if vocals_db:
        eq_m = eq_m + biquad_db("PK", 2500.0, vocals_db, 0.9)
    if np.any(eq_m):
        D = minphase(eq_m, 4096)
        mL, mR = fftconvolve(mL, D), fftconvolve(mR, D)
    if np.any(eq_s):
        D = minphase(eq_s, 4096)
        sL, sR = fftconvolve(sL, D), fftconvolve(sR, D)
    n = max(len(mL), len(sL))
    mL, mR, sL, sR = (np.concatenate([x, np.zeros(n - len(x))]) for x in (mL, mR, sL, sR))
    return 0.5 * np.stack([mL + sL, mR + sR, mL - sL, mR - sR], 1)


def bass_fit(K):
    """after the dry-bass split: flatten the centre's 30-400 Hz (perceived) to its 400-1000 Hz level, so the
    bass shelf sits on a smooth base with no hole where the dry bass hands over to the room"""
    c = smooth_grid_db(fdw(np.stack([K[:, 0] + K[:, 2], K[:, 1] + K[:, 3]], 1)), frac=3)
    ref = np.mean(c[(GRID >= 400) & (GRID <= 1000)])
    w = np.interp(np.log(GRID), np.log([300, 500]), [1, 0])
    return grid_to_f(np.clip(ref - c, -6, 6) * w)


def bass_compensation(B, K):
    """when reflections are scaled without direct bass: keep the bass level relative to the mids"""
    def pw(x):
        return smooth_oct(np.mean(np.abs(np.fft.rfft(x, N, axis=0)) ** 2, 1))
    d = 10 * np.log10(pw(B) / np.maximum(pw(K), 1e-30))
    d -= np.mean(d[(F >= 400) & (F <= 1000)])
    return d * np.clip((np.log(400) - LOGF) / (np.log(400) - np.log(150)), 0, 1)


def direct_bass(K, B, fc, width=1.0):
    """Cross from dry stereo bass to the room with a fourth-order Linkwitz–Riley pair.

    Each ear keeps its direct arrival and centre level. The low-band width matrix
    has unity mid gain and the same side gain as the high band.
    """
    centre = K[:, :2] + K[:, 2:]
    arrivals = np.array([onset(B[:, 0]), onset(B[:, 3])])
    gains = np.array([band_rms(ear, 400, 1000) for ear in centre.T])

    # A measured room can have inverted polarity. Select one polarity for both
    # ears using their in-phase mid response across the crossover region.
    nfft = 1 << (max(len(K), 4096) - 1).bit_length()
    f = np.fft.rfftfreq(nfft, 1 / FS)
    band = (f >= fc / np.sqrt(2)) & (f <= fc * np.sqrt(2))
    if np.any(band):
        wet = np.fft.rfft(centre, nfft, axis=0)[band]
        rotation = np.exp(2j * np.pi * f[band, None] * arrivals / FS)
        if np.sum((wet * rotation).real * gains) < 0:
            gains *= -1
    pad = np.zeros((FS // 4, 4))
    Kp = np.vstack([K, pad])
    D = np.zeros_like(Kp)
    same, cross = 0.5 * (1.0 + width), 0.5 * (1.0 - width)
    D[arrivals[0], [0, 2]] = gains[0] * np.array([same, cross])
    D[arrivals[1], [1, 3]] = gains[1] * np.array([cross, same])
    lp = butter(2, fc, "lowpass", fs=FS, output="sos")
    hp = butter(2, fc, "highpass", fs=FS, output="sos")
    return sosfilt(hp, sosfilt(hp, Kp, axis=0), axis=0) + sosfilt(lp, sosfilt(lp, D, axis=0), axis=0)


LAG_BANDS = np.array([20.0, 25.0, 31.5, 40.0, 50.0, 63.0, 80.0, 100.0, 125.0, 160.0, 200.0, 250.0])


def bass_lag(K, xp=np):
    """how many ms the bass energy lands after the click of a hit, per octave band: zero-phase band-passes of
    the centre image, Hilbert envelope peaks, relative to the 1-4 kHz peak"""
    c = np.pad(K[:, :2] + K[:, 2:], ((FS // 10, FS // 2), (0, 0)))

    def band(lo, hi):
        filt = butter(3, [lo, hi], "bandpass", fs=FS, output="sos")
        return sosfiltfilt(filt, c, axis=0)

    bands = [(1000.0, 4000.0)] + [(f / np.sqrt(2), f * np.sqrt(2)) for f in LAG_BANDS]
    if xp is np:
        peaks = [np.argmax(np.sum(np.abs(hilbert(band(lo, hi), axis=0)) ** 2, axis=1))
                 for lo, hi in bands]
        peaks = np.asarray(peaks)
    else:
        # The forward/reverse IIR stays in SciPy. One batched FP64 cuFFT computes
        # the Hilbert transform for every ear and octave band at the original length.
        real = xp.asarray(np.ascontiguousarray([band(lo, hi).T for lo, hi in bands]), dtype=xp.float64)
        h = xp.fft.rfft(real, axis=-1)
        h *= -1j
        h[..., 0] = 0
        if len(c) % 2 == 0:
            h[..., -1] = 0
        quadrature = xp.fft.irfft(h, n=len(c), axis=-1)
        peaks = xp.asnumpy(xp.argmax(xp.sum(real**2 + quadrature**2, axis=1), axis=-1))
    return (peaks[1:] - peaks[0]) / FS * 1000.0


ALIGN_MAX_MS = 12.0      # most the bass is pulled forward
ALIGN_SUB_MS = 10.0      # below 31.5 Hz (there's little there, and less pull keeps the filter short)
ALIGN_MARGIN_MS = 8.0    # extra delay to retain the leading part of the finite phase-correction filter


def align_bass(K, xp=np):
    """Reduce the measured delay of the bass envelope relative to the 1–4 kHz attack.
    Apply the same phase correction to all four paths so their relative phase is preserved.
    The correction approaches a pure delay above 700 Hz. Return the FIR and the added delay in ms."""
    cap = np.where(LAG_BANDS < 31.5, ALIGN_SUB_MS, ALIGN_MAX_MS)
    tau_b = np.zeros(len(LAG_BANDS))
    w = np.clip((np.log(250.0) - LOGF) / (np.log(250.0) - np.log(150.0)), 0, 1)
    w = 0.5 - 0.5 * np.cos(np.pi * w)
    out, D = K, 0.0
    for _ in range(3):
        lag = bass_lag(out, xp)
        if D and np.max(np.abs(lag[(LAG_BANDS >= 31.5) & (LAG_BANDS <= 125.0)])) < 0.5:
            break
        tau_b = np.clip(tau_b + lag, 0.0, cap)
        if not np.any(tau_b):
            return K, 0.0
        tau = np.interp(LOGF, np.log(LAG_BANDS), tau_b) * w
        D = float(np.ceil(tau.max()) + ALIGN_MARGIN_MS)
        phase = 2 * np.pi / 1000.0 * np.concatenate([[0.0], np.cumsum((tau[1:] + tau[:-1]) / 2 * np.diff(F))])
        # Integrating group delay leaves an arbitrary constant phase at high
        # frequencies. Return smoothly to the nearest full turn above the bass,
        # so a kick's upper harmonics keep their waveform and polarity.
        blend = 0.5 - 0.5 * np.cos(np.pi * np.clip((F - 200.0) / 500.0, 0.0, 1.0))
        phase += (2 * np.pi * np.rint(phase[-1] / (2 * np.pi)) - phase[-1]) * blend
        c = xp.fft.irfft(xp.exp(1j * xp.asarray(phase - 2 * np.pi * F * D / 1000.0)), N)
        if xp is not np:
            c = xp.asnumpy(c)
        c = c[:int((D + 300.0) * FS / 1000)].copy()
        m = FS // 20
        c[-m:] *= 0.5 + 0.5 * np.cos(np.pi * np.arange(m) / m)
        if xp is np:
            out = np.stack([fftconvolve(K[:, i], c) for i in range(K.shape[1])], 1)
        else:
            out = kick_convolve(K, c, xp)
    return out, D


def fit_ears(B, e):
    """360 Reality Audio-style personalisation: Sony fits the HRTF to photos of your ears. Here the pinna detail
    of the measured head is scaled in frequency (e > 1: larger ears, the notches move down), each ear's direct
    sound only, arrival time kept, and its 1/3-octave timbre held so only the direction cues change"""
    if abs(e - 1.0) < 1e-4:
        return B
    t = np.arange(len(B))
    out = B.copy()
    for i in range(B.shape[1]):
        x = B[:, i]
        if not np.any(x):
            continue
        o = onset(x)
        a = max(o - FS // 4000, 0)
        end = min(o + int(0.003 * FS) + 1, len(x))
        seg = x[a:end]
        wd = direct_window((t[a:end] - o) * (1000 / FS))
        p = np.abs(np.fft.rfft(seg * wd, N)) ** 2
        smooth = 10 * np.log10(smooth_oct(p, 3) + 1e-30)                 # timbre: kept
        detail = 10 * np.log10(p + 1e-30) - smooth                       # pinna peaks and notches: moved
        w = np.clip((LOGF - np.log(1500.0)) / (np.log(3000.0) - np.log(1500.0)), 0, 1)   # pinna cues only (>2 kHz)
        db = smooth + w * np.interp(F * e, F, detail) + (1 - w) * detail
        for _ in range(4):                                               # re-level so 1/3-octave power matches
            db -= 10 * np.log10(smooth_oct(10 ** (db / 10), 3) + 1e-30) - smooth
        g = minphase(np.clip(db - 10 * np.log10(p + 1e-30), -20, 20), 512)   # moves them, keeps the phase below
        # Crossfade the correction once. A unity fit leaves the waveform
        # unchanged even during the handoff from direct sound to reflections.
        filtered = fftconvolve(seg, g)[:len(seg)]
        out[a:end, i] = seg + wd * (filtered - seg)
    return out


def finalize(K):
    """Trim the quiet tail, preserve the direct delay and level the centre across both ears."""
    K = np.asarray(K, dtype=np.float64)
    if not np.any(K):
        return K.copy()
    power = np.sum(K ** 2, axis=1)
    n = min(120, len(K))
    env = np.convolve(power, np.ones(n) / n, "same")
    last = int(np.flatnonzero(env >= env.max() * 1e-9)[-1])
    end = min(len(K), last + 1 + 480)
    K = K[:end].copy()
    fade = end - last - 1
    if fade > 1:
        K[last + 1:] *= (0.5 + 0.5 * np.cos(np.linspace(0, np.pi, fade)))[:, None]
    level = band_rms(K[:, :2] + K[:, 2:], 400, 1000)
    return K / level if level > 1e-12 else K


def surround_response(B, dev):
    """Early binaural response of a pair of virtual surround speakers driven by +side and -side."""
    # Crop the pair together so measured time and level differences between ears survive.
    arrival = onset(B)
    start = max(0, arrival - FS // 1000)
    end = min(len(B), arrival + int(0.065 * FS))
    time = (np.arange(start, end) - arrival) / FS
    fade = 0.5 + 0.5 * np.cos(np.pi * np.clip((time - 0.025) / 0.040, 0, 1))
    side = (B[start:end, :2] - B[start:end, 2:]) * fade[:, None]
    corrected = np.column_stack([fftconvolve(side[:, ear], minphase(dev[ear])) for ear in range(2)])
    # The high-pass is on the new reflections alone. Its 10.7 ms group delay
    # separates these arrivals from the front image without delaying the original music.
    hp = firwin(1025, 500.0, fs=FS, pass_zero=False, window=("kaiser", 10.0))
    return fftconvolve(corrected, hp[:, None], axes=0), arrival - start


def reflection_allowance(front, reflection, ceiling):
    """Safe fraction of a side reflection at each frequency, with either input phase at either ear."""
    left, right = front[:, :2], front[:, 2:]
    dry = np.abs(left) + np.abs(right)
    wet = np.abs(left + reflection) + np.abs(right - reflection)
    # The row sum is convex in reflection strength. Linear interpolation of
    # these two bounds gives a conservative allowance between dry and wet.
    allowance = np.ones_like(dry)
    limited = (wet > ceiling) & (wet > dry)
    allowance[limited] = np.clip((ceiling - dry[limited]) / (wet[limited] - dry[limited]), 0, 1)
    return np.min(allowance, axis=1)


def keep_surround_headroom(K, reflection, ceiling):
    """Protect Fidelity's original trim by attenuating the added path in peak bands."""
    nfft = 1 << max(16, (2 * max(len(K), len(reflection)) - 1).bit_length())
    front = np.fft.rfft(K, nfft, axis=0)
    added = np.fft.rfft(reflection, nfft, axis=0)
    allowed = reflection_allowance(front, added, ceiling)
    if allowed.min() >= 1.0:
        return reflection

    # Broad, overlapping bands keep a narrow spectral peak from turning down
    # the whole rear image or creating a long ringing notch.
    freq = np.fft.rfftfreq(nfft, 1 / FS)
    nodes = np.r_[0.0, 250 * 2 ** (np.arange(27) / 4), FS / 2]
    gains = np.ones_like(nodes)
    for i in range(len(nodes)):
        lo, hi = nodes[max(i - 1, 0)], nodes[min(i + 1, len(nodes) - 1)]
        gains[i] = np.min(allowed[(freq >= lo) & (freq <= hi)])
    h = firwin2(513, nodes, gains, fs=FS, window="hann")
    shaped = fftconvolve(reflection, h[:, None], mode="same", axes=0)
    # Verify the realized finite filter against the same bound.
    final = reflection_allowance(front, np.fft.rfft(shaped, nfft, axis=0), ceiling)
    return shaped * final.min()


def allpass_ir(delays, g=0.45, length=2048):
    """Flat-magnitude Schroeder all-pass cascade for zero-coloration spatial decorrelation."""
    x = np.zeros(length, dtype=np.float64)
    x[0] = 1.0
    for d in delays:
        b = np.zeros(d + 1, dtype=np.float64)
        a = np.zeros(d + 1, dtype=np.float64)
        b[0], b[d] = -g, 1.0
        a[0], a[d] = 1.0, -g
        x = lfilter(b, a, x)
    fade = min(128, length // 8)
    x[-fade:] *= 0.5 + 0.5 * np.cos(np.linspace(0, np.pi, fade))
    return x


def add_atmos_array(K, layout, amount, space=0.0):
    """Fold the 7.1.4 surround and height pairs into true-stereo kernel K using decorrelated side feeds.

    Each pair is driven by (+S, -S) through independent flat-magnitude all-pass decorrelators,
    high-passed above the bass, and timed via Haas precedence delays so center vocals/mono stay
    anchored to the front while stereo width and ambience wrap 360 deg and overhead.
    When space == 0, only the direct anechoic HRTF (0-3 ms) of each speaker is used (no room reverb).
    """
    if not layout or amount <= 0.0:
        return K
    front_side = K[:, :2] - K[:, 2:]
    reference = band_rms(front_side, 700, 8000)
    if reference <= 1e-12:
        return K
    front_onset = onset(K)
    taps = 1025
    hp_delay = taps // 2
    total = np.zeros((len(K), 2), dtype=np.float64)

    for key, hp_hz, delay_ms, (f0_ms, f1_ms), rel_gain, hs_db, primes_l, primes_r in ATMOS_SPEAKERS:
        P = layout.get(key)
        if P is None:
            continue
        arr = onset(P)
        start = max(0, arr - FS // 1000)
        end_ms = 4.0 if space <= 0.0 else f1_ms
        end = min(len(P), arr + int(end_ms / 1000.0 * FS))
        t_ms = (np.arange(start, end) - arr) / FS * 1000.0
        d = direct_window(t_ms)
        if space <= 0.0:
            win = d
        else:
            tail = 0.5 + 0.5 * np.cos(np.pi * np.clip((t_ms - f0_ms) / max(f1_ms - f0_ms, 1.0), 0.0, 1.0))
            win = d + min(space, 1.5) * (1.0 - d) * tail
        Pw = P[start:end] * win[:, None]
        ap_l = allpass_ir(primes_l, g=0.4, length=1024)
        ap_r = allpass_ir(primes_r, g=0.4, length=1024)
        # Left speaker driven by +S, Right speaker driven by -S -> ear response to S is (ap_L*L_spk - ap_R*R_spk)
        ear_l = fftconvolve(Pw[:, 0], ap_l) - fftconvolve(Pw[:, 2], ap_r)
        ear_r = fftconvolve(Pw[:, 1], ap_l) - fftconvolve(Pw[:, 3], ap_r)
        pair_resp = np.column_stack([ear_l, ear_r])
        hp = firwin(taps, hp_hz, fs=FS, pass_zero=False, window=("kaiser", 10.0))
        pair_resp = fftconvolve(pair_resp, hp[:, None], axes=0)
        if hs_db:
            hs = minphase(biquad_db("HS", 8000.0, hs_db, 0.7), 1024)
            pair_resp = np.column_stack([fftconvolve(pair_resp[:, e], hs) for e in range(2)])
        meas = band_rms(pair_resp, 700, 8000)
        if meas <= 1e-12:
            continue
        pair_resp *= 0.5 * amount * rel_gain * reference / meas
        lead = (arr - start) + hp_delay
        target = front_onset + int(round(delay_ms * FS / 1000.0))
        shift = target - lead
        if shift < 0:
            pair_resp = pair_resp[-shift:]
            shift = 0
        out_len = shift + len(pair_resp)
        if out_len > len(total):
            total = np.pad(total, ((0, out_len - len(total)), (0, 0)))
        total[shift:out_len] += pair_resp

    result = np.pad(K, ((0, max(0, len(total) - len(K))), (0, 0)))
    result[:len(total), :2] += total
    result[:len(total), 2:] -= total
    return result


def add_surround(K, rear, amount, ceiling):
    """Add a measured ear response driven by (L-R)/2. Dual mono cancels in the added branch."""
    if rear is None or amount == 0:
        return K
    response, lead = rear
    reference = band_rms(K[:, :2] - K[:, 2:], 700, 8000)
    measured = band_rms(response, 700, 8000)
    if reference <= 1e-12 or measured <= 1e-12:
        return K
    reflection = (0.5 * amount * reference / measured) * response
    offset = max(0, onset(K) - lead)
    reflection = np.pad(reflection, ((offset, 0), (0, 0)))
    reflection = keep_surround_headroom(K, reflection, ceiling)
    end = len(reflection)
    result = np.pad(K, ((0, max(0, end - len(K))), (0, 0)))
    result[:end, :2] += reflection
    result[:end, 2:] -= reflection
    return result


# ---------------------------------------------------------------- level: as loud as ASH R01, without cut-outs
K_WEIGHT = np.array([[1.53512485958697, -2.69169618940638, 1.19839281085285, 1.0, -1.69065929318241, 0.73248077421585],
                     [1.0, -2.0, 1.0, 1.0, -1.99004745483398, 0.99007225036621]])   # ITU-R BS.1770 at 48 kHz
MID_BAND = butter(4, [300.0, 4000.0], "bandpass", fs=FS, output="sos")
STEP = 16                                    # control rate of the dynamics models (3 kHz)
LN707 = np.log(1 - np.sqrt(0.5))             # LSP time constants: time to cover 70.7 % of a step

# Dynamics for the loudness-matched variants: a slow broadband compressor with a
# high-passed detector, two independent bass bands, then a stereo-linked limiter.
LEVELER = dict(threshold=-10.0, ratio=2.0, knee=3.0, attack=300.0, release=2000.0, rms=250.0, hpf=100.0)
DBE = (dict(lo=20.0, hi=80.0, threshold=-12.0, ratio=4.0, knee=6.0, attack=10.0, release=200.0, rms=20.0, look=20.0),
       dict(lo=80.0, hi=120.0, threshold=-14.0, ratio=2.0, knee=6.0, attack=10.0, release=150.0, rms=15.0, look=20.0))
LIMIT = dict(threshold=-1.0, look=5.0, release=20.0)
HOT = ("pop -7", "edm -7.5")                  # hyper-compressed masters
_SOS = {}


def sos(kind, fc, order=2):
    key = (kind, fc if np.isscalar(fc) else tuple(fc), order)
    if key not in _SOS:
        _SOS[key] = butter(order, fc, kind, fs=FS, output="sos")
    return _SOS[key]


def loudness(x):
    """Integrated stereo programme loudness at 48 kHz, ITU-R BS.1770-5."""
    block, hop = 4 * FS // 10, FS // 10
    if len(x) < block:
        return -np.inf
    power = np.sum(sosfilt(K_WEIGHT, x, axis=0) ** 2, axis=1)
    energy = np.concatenate(([0.0], np.cumsum(power)))
    blocks = (energy[block::hop] - energy[:len(energy) - block:hop]) / block
    audible = blocks[blocks > 10 ** ((-70.0 + 0.691) / 10)]
    if not len(audible):
        return -np.inf
    gated = audible[audible > audible.mean() * 0.1]
    return 10 * np.log10(gated.mean()) - 0.691


def perceived(x):
    """Blend's custom level-matching score: gated LUFS and midband RMS, equally weighted."""
    return 0.5 * (loudness(x) + 10 * np.log10(np.mean(sosfilt(MID_BAND, x, axis=0) ** 2) + 1e-30))


def through(K, x):
    n = len(x)
    return np.stack([fftconvolve(x[:, 0], K[:, 0])[:n] + fftconvolve(x[:, 1], K[:, 2])[:n],
                     fftconvolve(x[:, 0], K[:, 1])[:n] + fftconvolve(x[:, 1], K[:, 3])[:n]], 1)


def follow(x, att_ms, rel_ms):
    """LSP-style envelope (one pole, attack while rising) on a control-rate array"""
    aa = np.exp(LN707 / max(att_ms * FS / 1000 / STEP, 1e-3))
    ar = np.exp(LN707 / max(rel_ms * FS / 1000 / STEP, 1e-3))
    out = np.empty(len(x))
    c = float(x[0])
    for i, v in enumerate(x.tolist()):
        c = v + (c - v) * (aa if v > c else ar)
        out[i] = c
    return out


def comp_gain(power, thr, ratio, knee, att, rel, rms_ms, look_ms=0.0):
    """gain (dB per sample) of an LSP feed-forward RMS compressor: knee from thr-knee to thr+knee"""
    n = max(int(rms_ms * FS / 1000), 1)
    e = np.concatenate([[0.0], np.cumsum(power)])
    m = (e[n:] - e[:-n]) / n
    m = np.concatenate([np.full(n - 1, m[0]), m])[STEP - 1::STEP]
    env = 20 * np.log10(follow(np.sqrt(np.maximum(m, 0.0)), att, rel) + 1e-9)
    over, k, w = env - thr, 1 - 1 / ratio, abs(knee)
    g = -np.where(over <= -w, 0.0, np.where(over >= w, over * k, k * (over + w) ** 2 / (4 * w)))
    g = np.interp(np.arange(len(power)), np.arange(len(g)) * STEP + STEP - 1, g)
    la = int(look_ms * FS / 1000)
    return np.concatenate([g[la:], np.full(la, g[-1])]) if la else g


def limiter_gr(y, thr_db=-1.0, look_ms=5.0, rel_ms=20.0):
    """Estimate linked gain reduction using a 4x intersample peak detector at 48 kHz."""
    n = len(y)
    nb = -(-n // STEP)
    interp = resample_poly(y, 4, 1, axis=0, window=("kaiser", 8.6))
    pk = np.maximum.reduceat(np.abs(interp).max(axis=1), np.arange(nb) * STEP * 4)
    pk = np.maximum(pk, np.maximum.reduceat(np.abs(y).max(axis=1), np.arange(nb) * STEP))
    req = minimum_filter1d(np.minimum(1.0, 10 ** (thr_db / 20) / np.maximum(pk, 1e-12)),
                           size=2 * max(int(round(look_ms * FS / 1000 / STEP)), 1) + 1)
    a = np.exp(-STEP / (rel_ms * FS / 1000))
    out = np.empty(nb)
    s = 1.0
    for i, v in enumerate(req.tolist()):
        s = v if v < s else v + (s - v) * a
        out[i] = s
    return -20 * np.log10(np.repeat(out, STEP)[:n])


def voice_comp(x, c):
    """one of your Voice preset's LSP compressors (RMS on Middle, its own sidechain filters, dry/wet)"""
    sc = (x[:, 0] + x[:, 1]) / 2
    if c["hpf-mode"] != "Off":
        sc = sosfilt(sos("highpass", c["hpf-frequency"]), sc)
    if c["lpf-mode"] != "Off":
        sc = sosfilt(sos("lowpass", c["lpf-frequency"]), sc)
    g = comp_gain(sc ** 2, c["threshold"], c["ratio"], c["knee"], c["attack"], c["release"], c["sidechain"]["reactivity"])
    wet = 10 ** ((g + c["makeup"] + c["wet"]) / 20) if c["wet"] > -80 else 0.0
    dry = 10 ** (c["dry"] / 20) if c["dry"] > -80 else 0.0
    return x * ((dry + wet) * 10 ** (c["output-gain"] / 20))[:, None]


def pre_dyn(x, dyn):
    """what your Voice-preset compressors in front do to the level (the upward multiband only lifts quiet
    detail, so leaving it out errs on the loud side)"""
    if dyn == "voice":
        x = voice_comp(x, VOICE_BLOCKS["compressor#1"])
    if dyn in ("voice", "gentle"):
        x = voice_comp(x, VOICE_BLOCKS["compressor#2"])
    return x


def post_dyn(y, leveler=True, guarded=True):
    """leveler > dual-band bass > limiter, as EasyEffects runs them. Returns output and gains (dB)"""
    st = {}
    if leveler:
        L = LEVELER
        det = np.max(np.abs(sosfilt(sos("highpass", L["hpf"]), y, axis=0)), 1) ** 2
        g = comp_gain(det, L["threshold"], L["ratio"], L["knee"], L["attack"], L["release"], L["rms"])
        y = y * 10 ** (g / 20)[:, None]
        st["leveler"] = g
    if guarded:
        parts, rest = [], y
        for i, b_ in enumerate(DBE):
            lp, hp = sos("lowpass", b_["hi"]), sos("highpass", b_["hi"])
            lo, rest = sosfilt(lp, sosfilt(lp, rest, axis=0), axis=0), sosfilt(hp, sosfilt(hp, rest, axis=0), axis=0)
            for later in DBE[i + 1:]:                         # keep the bands in phase, as the plugin does
                lp2, hp2 = sos("lowpass", later["hi"]), sos("highpass", later["hi"])
                lo = sosfilt(lp2, sosfilt(lp2, lo, axis=0), axis=0) + sosfilt(hp2, sosfilt(hp2, lo, axis=0), axis=0)
            det = np.max(sosfilt(sos("lowpass", b_["hi"]), sosfilt(sos("highpass", b_["lo"]), lo, axis=0), axis=0) ** 2, 1)
            g = comp_gain(det, b_["threshold"], b_["ratio"], b_["knee"], b_["attack"], b_["release"], b_["rms"], b_["look"])
            parts.append(lo * 10 ** (g / 20)[:, None])
            st[f"bass{i}"] = g
        y = sum(parts) + rest
    gr = limiter_gr(y, LIMIT["threshold"], LIMIT["look"], LIMIT["release"])
    st["limiter"] = gr
    return y * 10 ** (-gr / 20)[:, None], st


def _master(x, target):
    """'mastering': push into a limiter (2 ms lookahead, 60 ms release) until `target` LUFS"""
    x = x / np.abs(x).max() * 10 ** (-0.1 / 20)
    for _ in range(80):
        if target is None or loudness(x) >= target:
            break
        x = x * 10 ** (0.5 / 20)
        x = x * 10 ** (-limiter_gr(x, -0.1, 2.0, 60.0) / 20)[:, None]
        x = x / np.abs(x).max() * 10 ** (-0.1 / 20)
    return x


def _pop(rng, secs=8):
    """kick, snare, hats, bass line, chords and a voice"""
    n = FS * secs
    t = np.arange(n) / FS
    x = np.zeros((n, 2))
    beat = FS // 2
    tt = np.arange(beat) / FS
    for k, s0 in enumerate(range(0, n - beat, beat)):
        x[s0:s0 + beat] += 0.9 * (np.sin(2 * np.pi * (50 + 90 * np.exp(-tt * 35)) * tt) * np.exp(-tt * 9))[:, None]
        if k % 2:
            sn = rng.standard_normal(beat) * np.exp(-tt * 25) * 0.5 + np.sin(2 * np.pi * 190 * tt) * np.exp(-tt * 30) * 0.4
            x[s0:s0 + beat] += np.stack([sn, sn * 0.9], 1)
        for h in range(4):
            hs = s0 + h * beat // 4
            hh = sosfilt(sos("highpass", 7000.0), rng.standard_normal(beat // 4) * np.exp(-tt[:beat // 4] * 60) * 0.15)
            x[hs:hs + beat // 4] += np.stack([hh * 0.8, hh], 1)
    f0 = 55 * 2 ** (np.floor(t / 2) % 4 / 12 * 5)
    x += sosfilt(sos("lowpass", 300.0, 4), np.sign(np.sin(2 * np.pi * np.cumsum(f0) / FS)) * 0.35)[:, None]
    for fr in (220, 277, 330, 440):
        ph = rng.uniform(0, 6.28, 2)
        x[:, 0] += 0.06 * np.sin(2 * np.pi * fr * t + ph[0]) * (1 + 0.3 * np.sin(2 * np.pi * 0.3 * t))
        x[:, 1] += 0.06 * np.sin(2 * np.pi * fr * 1.003 * t + ph[1]) * (1 + 0.3 * np.sin(2 * np.pi * 0.27 * t))
    src = np.sign(np.sin(2 * np.pi * np.cumsum(200 * (1 + 0.1 * np.sin(2 * np.pi * 3 * t))) / FS))
    voice = sum(sosfilt(sos("bandpass", (fc - bw, fc + bw)), src) for fc, bw in ((700, 100), (1200, 150), (2600, 300)))
    return x + 0.25 * (voice * (np.sin(2 * np.pi * 1.5 * t) > -0.2))[:, None]


def _edm(rng, secs=8):
    """four-on-the-floor kick, a sustained 45 Hz sub ducked by it, a saw lead, hats"""
    n = FS * secs
    t = np.arange(n) / FS
    beat = FS // 2
    tt = np.arange(beat) / FS
    x = np.zeros((n, 2))
    env = np.ones(n)
    for s0 in range(0, n - beat, beat):
        x[s0:s0 + beat] += 0.8 * (np.sin(2 * np.pi * (45 + 110 * np.exp(-tt * 40)) * tt) * np.exp(-tt * 7))[:, None]
        env[s0:s0 + beat] = 1 - 0.7 * np.exp(-tt * 12)
    sub = 0.5 * np.sin(2 * np.pi * 45 * t) * env
    saw = sum(np.sin(2 * np.pi * k * (330 + d) * t) / k for k in range(1, 30) for d in (-1.5, 1.5)) * 0.03
    saw = sosfilt(sos("lowpass", 4000.0), saw) * env
    hat = np.zeros(n)
    for s0 in range(beat // 2, n - beat, beat):
        hat[s0:s0 + 2400] += rng.standard_normal(2400) * np.exp(-np.arange(2400) / FS * 80) * 0.2
    hat = sosfilt(sos("highpass", 8000.0), hat)
    x[:, 0] += sub + saw + hat * 0.9
    x[:, 1] += sub + saw * 0.95 + hat
    return x


def _film(rng, secs=8):
    """dialog around -27 LUFS with an explosion in the middle"""
    n = FS * secs
    t = np.arange(n) / FS
    src = np.sign(np.sin(2 * np.pi * np.cumsum(140 * (1 + 0.15 * np.sin(2 * np.pi * 2.3 * t))) / FS))
    v = sum(sosfilt(sos("bandpass", (fc - bw, fc + bw)), src) for fc, bw in ((500, 80), (1500, 200), (2500, 300)))
    v = v * ((np.sin(2 * np.pi * 2.7 * t) > 0) & (np.sin(2 * np.pi * 0.4 * t) > -0.6))
    x = np.stack([v, v], 1)
    x = x * 10 ** ((-27.0 - loudness(x)) / 20)
    i, m = int(3.0 * FS), int(1.2 * FS)
    tm = np.arange(m) / FS
    boom = rng.standard_normal(m) * np.exp(-tm * 5) + 2 * np.sin(2 * np.pi * (35 + 60 * np.exp(-tm * 10)) * tm) * np.exp(-tm * 3)
    boom = sosfilt(sos("highpass", 25.0), boom)
    x[i:i + m] += np.stack([boom, boom], 1) / np.abs(boom).max() * 0.95
    return x


_MATERIAL = {}


def test_material():
    """programme to set the level against: pop masters at -7/-9/-12 LUFS, the -7 one turned down to -14 LUFS
    (what Spotify/YouTube play), the same mix unmastered, a sub-heavy EDM master, a film scene"""
    if not _MATERIAL:
        pop = _pop(np.random.default_rng(1))
        for name, target in (("pop -7", -7.0), ("pop -9", -9.0), ("pop -12", -12.0)):
            _MATERIAL[name] = _master(pop, target)
        _MATERIAL["stream -14"] = _MATERIAL["pop -7"] * 10 ** ((-14.0 - loudness(_MATERIAL["pop -7"])) / 20)
        _MATERIAL["dynamic"] = _master(pop, None)
        _MATERIAL["edm -7.5"] = _master(_edm(np.random.default_rng(5)), -7.5)
        _MATERIAL["film"] = _film(np.random.default_rng(13))
    return _MATERIAL


_REF = {}


def reference(Kref):
    """perceived loudness of each test programme through the reference (convolver + -1 dB limiter, 2 ms
    lookahead, 20 ms release: your 'ASH R01' preset)"""
    if _REF.get("kernel") is not Kref:
        out = {}
        for k, x in test_material().items():
            y = through(Kref, x)
            out[k] = perceived(y * 10 ** (-limiter_gr(y, -1.0, 2.0, 20.0) / 20)[:, None])
        _REF.update(kernel=Kref, scores=out)
    return _REF["scores"]


def level(K, Kref, dyn, leveler, guarded=True, offsets=(0.0,), extra=0.0):
    """input gain (dB) that makes the preset at least as loud as the reference on every test programme
    (within 0.3 dB; 0.7 dB on hyper-compressed masters, which R01 only makes louder by limiting 4-7 dB,
    which is the pumping), plus each of `offsets`, minus `extra` headroom. Returns [(gain, stats), ...]"""
    ref = reference(Kref)
    tgt = {k: v - (0.7 if k in HOT else 0.3) for k, v in ref.items()}
    pre = {k: through(K, pre_dyn(x, dyn)) for k, x in test_material().items()}

    def ok(g):
        return all(perceived(post_dyn(y * 10 ** (g / 20), leveler, guarded)[0]) >= tgt[k] for k, y in pre.items())
    lo, hi = -20.0, 12.0
    if ok(lo):
        best = lo
    elif not ok(hi):
        best = hi
    else:
        while hi - lo > 0.05:
            mid = (lo + hi) / 2
            lo, hi = (lo, mid) if ok(mid) else (mid, hi)
        best = hi
    res = []
    for off in offsets:
        g = float(np.ceil((best + off - extra) * 10) / 10)
        st = {}
        for k, y in pre.items():
            out, d = post_dyn(y * 10 ** (g / 20), leveler, guarded)
            sub, punch = -d.get("bass0", np.zeros(1)), -d.get("bass1", np.zeros(1))
            st[k] = dict(vs_ref=perceived(out) - ref[k], limiter=float(np.mean(d["limiter"])),
                         sub=float(np.mean(sub)), kick=max(0.0, float(np.percentile(punch, 95))),
                         leveler=float(-np.mean(d.get("leveler", 0.0))))
        res.append((g, st))
    return res


def punchy_level(K, Kref, offsets=(0.0,)):
    """Calibrate input gain for compressor-free Atmos: match ASH R01 on real-world music/film
    while keeping kick transients untouched on -14 LUFS streams (<=1.5 dB avg limiter GR)."""
    ref = reference(Kref)
    pre = {k: through(K, x) for k, x in test_material().items()}
    eval_keys = ("stream -14", "dynamic", "pop -12", "film")

    def eval_g(g):
        scale = 10 ** (g / 20)
        outs = {}
        for k, y in pre.items():
            ys = y * scale
            gr = limiter_gr(ys, -0.5, 2.0, 30.0)
            outs[k] = (ys * 10 ** (-gr / 20)[:, None], gr)
        return outs

    # Pick highest gain up to +4 dB that matches ASH R01 without squashing stream transients
    best = -6.0
    for g in np.linspace(-6.0, 4.0, 101):
        outs = eval_g(g)
        stream_gr = float(np.mean(outs["stream -14"][1]))
        hot_gr = max(float(np.mean(outs[k][1])) for k in HOT)
        if stream_gr > 1.5 or hot_gr > 6.5:
            break
        best = float(g)
        if all(perceived(outs[k][0]) >= ref[k] - 0.1 for k in eval_keys):
            break
    res = []
    for off in offsets:
        g = float(np.round((best + off) * 10) / 10)
        outs = eval_g(g)
        st = {}
        for k, (out, gr) in outs.items():
            st[k] = dict(vs_ref=perceived(out) - ref[k], limiter=float(np.mean(gr)),
                         sub=0.0, kick=0.0, leveler=0.0)
        res.append((g, st))
    return res


def r01_reference(dev):
    """'ASH R01' for this device: R01's true-stereo BRIR with the same device correction, centre image at
    0 dB around 1 kHz, as your ASH R01 preset is built"""
    sr, B = fetch("BRIRs/R01/BRIR_R01_C1_True_Stereo.wav")
    B = to48(sr, B)
    firs = [minphase(d) for d in dev]
    K = np.stack([fftconvolve(B[:, i], firs[(0, 1, 0, 1)[i]]) for i in range(4)], 1)
    return K / band_rms(K[:, 0] + K[:, 2], 500, 2000)


# ---------------------------------------------------------------- EasyEffects preset pieces
def p_dbe():
    """the dual-band dynamic bass as an EasyEffects multiband compressor (same LSP plugin as your Voice preset's):
    band 0 below 80 Hz, band 1 80-120 Hz, band 2 above 120 Hz untouched"""
    m = copy.deepcopy(VOICE_BLOCKS["multiband_compressor#0"])
    m.update({"dry": -80.01, "wet": 0.0, "output-gain": 0.0, "input-gain": 0.0})
    for i, b_ in enumerate(DBE):
        band = m[f"band{i}"]
        band.update({"compressor-enable": True, "compression-mode": "Downward", "attack-threshold": b_["threshold"],
                     "ratio": b_["ratio"], "knee": -b_["knee"], "attack-time": b_["attack"], "release-time": b_["release"],
                     "makeup": 0.0, "release-threshold": -80.01, "sidechain-mode": "RMS", "sidechain-type": "Internal",
                     "sidechain-reactivity": b_["rms"], "sidechain-lookahead": b_["look"], "sidechain-source": "Max",
                     "sidechain-custom-lowcut-filter": True, "sidechain-lowcut-frequency": b_["lo"],
                     "sidechain-custom-highcut-filter": True, "sidechain-highcut-frequency": b_["hi"]})
        if i:
            band.update({"enable-band": True, "split-frequency": b_["lo"]})
    top = m[f"band{len(DBE)}"]
    top.update({"enable-band": True, "split-frequency": DBE[-1]["hi"], "compressor-enable": False,
                "sidechain-lookahead": DBE[-1]["look"]})
    for i in range(len(DBE) + 1, 8):
        m[f"band{i}"]["enable-band"] = False
    return m


def p_leveler():
    """the slow leveler as an EasyEffects compressor (same LSP plugin as your Voice preset's)"""
    c = copy.deepcopy(VOICE_BLOCKS["compressor#2"])
    L = LEVELER
    c.update({"mode": "Downward", "threshold": L["threshold"], "ratio": L["ratio"], "knee": -L["knee"],
              "attack": L["attack"], "release": L["release"], "release-threshold": -80.01, "makeup": 0.0,
              "dry": -80.01, "wet": 0.0, "input-gain": 0.0, "output-gain": 0.0, "stereo-split": False,
              "hpf-mode": "12 dB/oct", "hpf-frequency": L["hpf"], "lpf-mode": "Off", "lpf-frequency": 20000.0})
    c["sidechain"].update({"type": "Feed-forward", "mode": "RMS", "source": "Max", "reactivity": L["rms"],
                           "lookahead": 0.0, "preamp": 0.0})
    return c


def p_limiter():
    off = -80.01
    return {"alr": False, "alr-attack": 5.0, "alr-knee": 0.0, "alr-knee-smooth": -5.0, "alr-release": 50.0,
            "attack": 3.0, "bypass": False, "dithering": "None", "gain-boost": False, "input-gain": 0.0,
            "input-to-link": off, "input-to-sidechain": off, "link-to-input": off, "link-to-sidechain": off,
            "lookahead": 5.0, "mode": "Herm Thin", "output-gain": 0.0, "oversampling": "True Peak/24 bit",
            "release": 20.0, "sidechain-preamp": 0.0, "sidechain-to-input": off, "sidechain-to-link": off,
            "sidechain-type": "Internal", "stereo-link": 100.0, "threshold": -1.0}


def p_loudness():
    return {"bypass": False, "input-gain": 0.0, "output-gain": 0.0, "mode": "IIR", "fft": "4096",
            "iir-approximation": "High", "std": "ISO226-2023", "volume": 0.0, "clipping": False,
            "clipping-range": 6.0}


def p_autogain(target):
    return {"bypass": False, "input-gain": 0.0, "output-gain": 0.0, "target": target, "silence-threshold": -70.0,
            "maximum-history": 15, "reference": "Geometric Mean (MSI)", "force-silence": False}


def dynamics(kind):
    """front-end processors taken from your Voice preset"""
    if kind == "none":
        return []
    vb = copy.deepcopy(VOICE_BLOCKS)
    if kind == "voice":                                   # your whole Voice chain
        # its expander (-50 dB, 1.8:1, 45 ms to open) clipped the start of quiet words; now it only sinks the
        # noise floor (-60 dB, 1.4:1) and opens in 3 ms, so speech never cuts out
        vb["expander#0"].update({"threshold": -60.0, "ratio": 1.4, "attack": 3.0, "release": 300.0})
        return [(k, vb[k]) for k in ("expander#0", "filter#0", "multiband_compressor#0", "compressor#1",
                                     "compressor#2", "deesser#0")]
    mbc = vb["multiband_compressor#0"]
    mbc["output-gain"] = -3.5     # its dry 0 dB + wet -6 dB adds up to +3.5 dB; keep loud parts at unity
    if kind == "game":                                    # upward lift of quiet sounds (THX normalization idea)
        return [("filter#0", vb["filter#0"]), ("multiband_compressor#0", mbc), ("deesser#0", vb["deesser#0"])]
    return [("filter#0", vb["filter#0"]), ("multiband_compressor#0", mbc), ("compressor#2", vb["compressor#2"]),
            ("deesser#0", vb["deesser#0"])]


def ee_dir(explicit):
    if explicit:
        return Path(explicit).expanduser()
    flat = Path.home() / ".var/app/com.github.wwmm.easyeffects/data/easyeffects"
    return flat if flat.is_dir() else Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "easyeffects"


def export_samples(K, ir_rate, xp):
    """Resample the offline design target for a requested playback rate."""
    if ir_rate != FS:
        # A discrete impulse is normalized by its sum. A waveform resampler
        # preserves amplitude, so compensate for the change in sample count.
        divisor = int(np.gcd(FS, ir_rate))
        up, down = ir_rate // divisor, FS // divisor
        factor = max(up, down)
        lowpass = firwin(128 * factor + 1, 1 / factor, window=("kaiser", 10.0))
        if xp is np:
            K = resample_poly(K, up, down, axis=0, window=lowpass) * (down / up)
        else:
            from cupyx.scipy.signal import resample_poly as cuda_resample
            result = cuda_resample(xp.asarray(K), up, down, axis=0, window=xp.asarray(lowpass))
            K = xp.asnumpy(result * (down / up))
    return np.asarray(K, dtype=np.float32)


def native_filters(K, rate=FS, *, spatial=False, room=False, surround=0.0):
    space = spatial_plugins(K, rate, spatial=spatial, room=room, surround=surround)
    eq = fit_native_eq(K, rate, crossfeed=dict(space).get("crossfeed#0"))
    filters = [eq, *space]
    if eq[0] == "midside_equalizer#0":
        ears = fit_ear_balance(K, rate, mid_side=True)
        if ears is not None:
            filters.append(ears)
    return filters


def peak_trim(filters, ceiling, *, transients=False):
    """Input trim for the fitted playback EQ across supported graph rates."""
    equalizers = [plugin for plugin in filters if plugin[0].startswith(("equalizer#", "midside_equalizer#"))]
    bound = max(np.prod([eq_peak_bound(eq, rate, transients=transients) for eq in equalizers])
                for rate in GRAPH_RATES)
    return float(np.floor(10 * (ceiling - 20 * np.log10(bound))) / 10)


def set_eq_gain(filters, gain):
    if not np.isfinite(gain) or not -36.0 <= gain <= 36.0:
        raise SystemExit(f"Required EQ input gain {gain:+.1f} dB is outside the EasyEffects range. "
                         "Reduce the EQ boost or adjust --level.")
    filters[0][1]["input-gain"] = float(gain)


def tune_headphone(plugins, model, *, rate=FS, target_db=5.0, trim=0.0, max_input=0.0, level_offset=0.0):
    """Set bass and digital headroom from the actual fitted stereo EQ."""
    plugins[:] = [(key, cfg) for key, cfg in plugins if not
                  (key.startswith("loudness#") and not cfg.get("clipping") and
                   all(cfg.get(k, 0) == 0 for k in ("volume", "input-gain", "output-gain")))]
    for key, cfg in plugins:
        if key == "multiband_compressor#1":
            # The calibrated bass shelf replaces the secondary bass compressor.
            # Game and Voice keep their upstream dynamics.
            cfg["bypass"] = True
            cfg["band0"]["makeup"] = min(cfg["band0"]["makeup"], 0.0)
    cut = shape_headphone_bass(plugins, rate, target_db=target_db)
    limiter = next((cfg for key, cfg in plugins if key.startswith("limiter#") and not cfg["bypass"]), None)
    ceiling = limiter["threshold"] - 2.0 if limiter else -1.0
    if limiter:
        # Leave room for reconstruction peaks after the limiter's oversampling filter.
        limiter["output-gain"] = min(limiter["output-gain"], -1.0)
    bound = max(headphone_eq_bound(plugins, r, transients=limiter is None) for r in GRAPH_RATES)
    safe = min(0.0, max_input, float(np.floor(10 * (ceiling - 20 * np.log10(bound))) / 10)) + level_offset
    equalizers = [(key, cfg) for key, cfg in plugins
                  if key.startswith(("equalizer#", "midside_equalizer#")) and not cfg["bypass"]]
    primary = equalizers[0][1]
    nova = re.fullmatch(r"SteelSeries Arctis Nova(?: [^,]+)?", model, flags=re.IGNORECASE) is not None
    gain = -7.0 if nova else max(safe, -36.0)
    output = round(primary["output-gain"] + min(0.0, safe - gain), 2)
    if not np.isfinite(output) or not -36.0 <= output <= 36.0:
        raise SystemExit("The headphone EQ exceeds the available gain range. Reduce the correction boost.")
    primary["output-gain"] = output
    gain = round(gain + trim, 2)
    set_eq_gain(equalizers, gain)
    print(f"    {model}: bass shelf {-cut:+.2f} dB, EQ input {gain:+.2f} dB, output {output:+.2f} dB")
    return gain


def write_preset(root, name, plugins):
    """Publish one self-contained JSON atomically, including when replacing a legacy preset."""
    directory = root / "output"
    directory.mkdir(parents=True, exist_ok=True)
    output = {"blocklist": [], "plugins_order": [key for key, _ in plugins], **dict(plugins)}
    payload = json.dumps({"output": output}, indent=4, allow_nan=False)
    with tempfile.TemporaryDirectory(dir=directory, prefix=".blend-") as stage:
        preset = Path(stage) / "preset"
        preset.write_text(payload, encoding="utf-8")
        preset.replace(directory / f"{name}.json")


def chain(a, dyn, filters, guarded=True, leveler=True):
    lead = [("autogain#0", p_autogain(-16.0))] if a.leveler else []
    tail = ([("compressor#3", p_leveler())] if leveler else []) + ([("multiband_compressor#1", p_dbe())] if guarded else [])
    return (lead + dynamics(dyn) + [("loudness#0", p_loudness())] + filters +
            tail + [("limiter#0", p_limiter()), ("level_meter#0", {"bypass": False})])


def binaural_with_fidelity_bass(K):
    """Use Fidelity's low-frequency matrix and a shared, direct path above the crossover."""
    taps = 1537
    lp = firwin(taps, 315.0, fs=FS, window=("kaiser", 10.0))
    # Align the direct path to the positive, common response of the two
    # ipsilateral paths in the overlap band. One delay preserves inter-ear timing.
    overlap = firwin(taps, [230.0, 405.0], fs=FS, pass_zero=False, window=("kaiser", 10.0))
    direct = (K[:, 0] + K[:, 3]) / 2
    delay = int(np.argmax(fftconvolve(direct, overlap, mode="same")))
    dry = np.zeros_like(K)
    dry[delay, [0, 3]] = 1.0
    # LP * Fidelity + (delayed impulse - LP) * dry. Both branches have
    # identical crossover delay; the high band carries the original two ear signals.
    hybrid = fftconvolve(K - dry, lp[:, None], axes=0)
    hybrid[taps // 2 + delay, [0, 3]] += 1.0
    return hybrid


def write_fidelity(root, name, K, trim, autogain=False, rear=None, surround=0.0, binaural_bass=False,
                   spatial=False, room=False, strength=0.0, headphone="Universal", target_db=5.0):
    """Reserve headroom for full-scale tones, including L/R adding in phase at either ear.

    This frequency-response bound covers sustained sinusoids. Transients can
    still exceed it, so keep a linked true-peak limiter after the native filters.
    """
    nfft = 1 << max(16, (2 * len(K) - 1).bit_length())
    H = np.abs(np.fft.rfft(K, nfft, axis=0))
    peak = max(np.max(H[:, 0] + H[:, 2]), np.max(H[:, 1] + H[:, 3]))
    headroom = max(0.0, 20 * np.log10(max(peak, 1e-12)))
    gain = float(np.floor(10 * (LIMIT["threshold"] - headroom + trim)) / 10)
    # Use the unmodified reference headroom when adding the surround paths.
    ceiling = 10 ** ((LIMIT["threshold"] - gain + trim) / 20)
    K = binaural_with_fidelity_bass(K) if binaural_bass else add_surround(K, rear, surround, ceiling)
    filters = native_filters(K, spatial=spatial, room=room, surround=strength)
    plugins = [("autogain#0", p_autogain(-16.0))] if autogain else []
    plugins += filters + [("limiter#0", p_limiter()), ("level_meter#0", {"bypass": False})]
    if headphone is None:
        gain = min(gain, peak_trim(filters, LIMIT["threshold"] - 1.0) + trim)
        set_eq_gain(filters, gain)
    else:
        gain = tune_headphone(plugins, headphone, target_db=target_db, trim=trim)
    write_preset(root, name, plugins)
    print(f"    '{name}': EQ input {gain:+.1f} dB, limiter set to {LIMIT['threshold']:.1f} dBTP")



def build_binaural(a, root, push):
    model, path, factory = headphone_profile(a.hp, a.eq)
    common = sum((eq_file_db(p) for p in (factory, a.eq) if p), np.zeros_like(F))
    dev = headphone_correction(path) if path else (0, 0)
    ears = [minphase(common + d) for d in dev] if path or a.eq else [np.ones(1)] * 2
    K = np.zeros((max(128, len(ears[0])), 4))
    K[:len(ears[0]), 0], K[:len(ears[1]), 3] = ears
    label = a.name or (model if a.hp and model != "Universal" else Path(a.eq).stem if a.eq else "")
    name = "Blend Binaural" + (f" ({label})" if label else "")
    write_fidelity(root, name, K, push, headphone=model, target_db=bass_target(a))
    print(f"into {root}. Pick '{name}' for a headphone mix rendered upstream.")


def kick_convolve(samples, fir, xp):
    """Linear convolution along time, broadcasting one FIR over all stereo paths."""
    if xp is np:
        return fftconvolve(samples, fir[:, None], axes=0)
    length = len(samples) + len(fir) - 1
    size = 1 << (length - 1).bit_length()
    h = xp.fft.rfft(xp.asarray(fir, dtype=xp.float64), size)[:, None]
    signal = xp.fft.rfft(xp.asarray(samples, dtype=xp.float64), size, axis=0)
    return xp.asnumpy(xp.fft.irfft(signal * h, size, axis=0)[:length])


def portable_kick_base(a, reference, xp):
    """Choose or adapt the Tight Kick design reference for the selected output."""
    speaker = a.speakers
    label = {"laptop": "Laptop Speakers", "desktop": "Desktop Speakers"}.get(speaker, "Universal")
    path = a.hp_path
    if not speaker:
        label = a.headphone
    if path == APPLE_CORRECTION:
        if not a.eq:
            return reference, label, False
        custom = minphase(eq_file_db(a.eq), xp=xp)
        return (kick_convolve(reference, custom, xp),
                f"{label}, {Path(a.eq).stem}", True)
    if a.binaural:
        # The saved Atmos Binaural response contains the same average AirPods
        # correction on both ears. Undo it on every path, retaining the shared
        # listening target and the full-band voicing of the reference.
        reference_file = DATA / Path(APPLE_CORRECTION).name
        try:
            sr, hp = read_ir_wav(reference_file, reference_file.name)
        except (OSError, ValueError) as error:
            raise SystemExit(f"Cannot read the bundled AirPods reference correction: {error}") from None
        inverse = minphase(-tame(mag_db(hp[:, 0], sr)), xp=xp)
        base = finalize(kick_convolve(reference, inverse, xp))
        if path:
            left, right = headphone_correction(path)
            # A device correction acts on the ear receiving the sound, including its cross path.
            left = kick_convolve(base[:, ::2], minphase(left, xp=xp), xp)
            right = kick_convolve(base[:, 1::2], minphase(right, xp=xp), xp)
            base = np.column_stack((left[:, 0], right[:, 0], left[:, 1], right[:, 1]))
        for correction in (a.factory_eq, a.eq):
            if correction:
                base = kick_convolve(base, minphase(eq_file_db(correction), xp=xp), xp)
        if a.eq:
            label += f", {Path(a.eq).stem}"
        return base, label, True

    transition = 0.5 - 0.5 * np.cos(np.pi * np.clip(np.log2(np.maximum(F, 1.0) / 150.0), 0, 1))
    voice_base = (tone_db(parse_mix(ATMOS_MIX)) + atmos_punch_db(MODES["music"]) +
                  biquad_db("PK", 2500.0, 1.0, 0.9))
    bass = mag_db(reference[:, 0], FS)
    if speaker == "laptop":
        # Reuse the Sharp preset's kick body without the AirPods subwoofer shelf.
        bass = biquad_db("PK", 150.0, 2.0, 1.0)
        bass += biquad_db("PK", 125.0, 1.65, 1.05) * log_window(65.0, 95.0, 160.0, 280.0)
    db = (1.0 - transition) * bass + transition * voice_base
    if speaker:
        db += biquad_db("HP", 100.0 if speaker == "laptop" else 20.0)

    device = [np.zeros_like(F), np.zeros_like(F)]
    if path:
        # HpCFs target a diffuse field. Add the matching headphone target in the
        # upper range; in the saved bass range only replace the AirPods calibration.
        sr, hp = fetch(path)
        ref_rate, ref_hp = read_ir_wav(DATA / Path(APPLE_CORRECTION).name, APPLE_CORRECTION)
        sr_h, target = fetch("Additional_Filters/FIRs_Stereo/Diffuse-Field_Target_to_Harman_Target.wav")
        harman = mag_db(target[:, 0], sr_h)
        mids = (F >= 500) & (F <= 2000)
        harman -= np.mean(harman[mids])
        for ear in range(2):
            hp_db = tame(mag_db(hp[:, ear % hp.shape[1]], sr))
            ref_db = tame(mag_db(ref_hp[:, ear % ref_hp.shape[1]], ref_rate))
            device[ear] = hp_db + transition * harman - (1 - transition) * ref_db
        # Preserve inter-ear level differences and discard measurement-band edge rolloff.
        offset = np.mean([np.mean(d[mids]) for d in device])
        bandwidth = log_window(10.0, 20.0, 15000.0, 21000.0)
        device = [np.clip(d - offset * transition, -12.0, 6.0) * bandwidth for d in device]
    if a.factory_eq:
        db += eq_file_db(a.factory_eq)
    if a.eq:
        custom = eq_file_db(a.eq)
        if speaker == "laptop":
            # A custom low shelf must not undo the speaker's protection below its kick band.
            custom = np.minimum(custom, 0.0) + np.maximum(custom, 0.0) * log_window(70, 110, 23000, 24000)
        db += custom
        label = f"{label}, {Path(a.eq).stem}"
    kernel = np.zeros((16384, 4))
    for ear, path_db in enumerate(device):
        kernel[:, 3 * ear] = minphase(db + path_db, xp=xp)
    return kernel, label, True


def align_portable_kick(kernel, delay_ms, xp):
    """Give the bass a common group delay while preserving relative ear phase."""
    h = xp.fft.rfft(xp.asarray(kernel, dtype=xp.float64), N, axis=0)
    phase = xp.unwrap(xp.angle(h[:, 0] + h[:, 3]))
    ramp = np.clip(np.log2(np.maximum(F, 1.0) / 180.0) / 1.8, 0.0, 1.0)
    low = 0.5 + 0.5 * np.cos(np.pi * ramp)
    shift = round(FS * delay_ms / 1000.0)
    correction = xp.exp(-1j * (xp.asarray(low) * phase + xp.asarray(2 * np.pi * F * shift / FS)))
    aligned = xp.fft.irfft(h * correction[:, None], N, axis=0)[:shift + len(kernel)].copy()
    # Smooth the small residuals at either end of the finite correction.
    edge = FS // 500
    fade = 0.5 - 0.5 * xp.cos(xp.linspace(0, np.pi, edge))
    aligned[:edge] *= fade[:, None]
    aligned[-edge:] *= fade[::-1, None]
    return aligned if xp is np else xp.asnumpy(aligned)


def build_tight_kick(a, root, push):
    """Generate the saved AirPods reference or a Tight Kick preset for another output."""
    a.headphone, a.hp_path, a.factory_eq = (None, None, None) if a.speakers else headphone_profile(
        a.hp or ("none" if a.eq else "AirPods Max"), a.eq)
    if not a.speakers and not a.hp_path:
        a.universal = True
    mode = getattr(a, "compute", "auto")
    if mode != "cpu":
        try:
            import cupy as cp
            # Exercise the required driver, allocator and FP64 cuFFT before processing.
            cp.fft.rfft(cp.ones(64, dtype=cp.float64)).get()
        except Exception as error:
            if mode == "cuda":
                raise SystemExit(f"CUDA Tight Kick build unavailable: {error}") from None
            print(f"CUDA unavailable; using CPU for Tight Kick ({error}).", file=sys.stderr)
        else:
            try:
                return render_tight_kick(a, root, push, cp)
            except Exception as error:
                if not type(error).__module__.startswith(("cupy.", "cupy_backends.")):
                    raise
                if mode == "cuda":
                    raise SystemExit(f"CUDA Tight Kick build failed: {error}") from None
                print(f"CUDA failed; retrying Tight Kick on CPU ({error}).", file=sys.stderr)
    return render_tight_kick(a, root, push, np)


def render_bass_profile(a, root, push, xp):
    """Export a saved listening profile, removing the AirPods correction for Universal."""
    profile = {"combined": "Combined Bass", "tactile": "Combined Bass Tactile"}[a.bass_profile]
    prefix = "Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals"
    source = Path(__file__).resolve().parent / "presets" / f"{prefix} (AirPods Max 2, {profile}).json"
    try:
        preset = json.loads(source.read_text(encoding="utf-8"))["output"]
        plugins = [(key, preset[key]) for key in preset["plugins_order"]]
        primary = preset["midside_equalizer#0"]
        if a.universal:
            rate, correction = read_ir_wav(DATA / Path(APPLE_CORRECTION).name, APPLE_CORRECTION)
            measured = tame(mag_db(correction[:, 0], rate))
            reference = np.mean(measured[(F >= 500) & (F <= 2000)])
            # Remove the reference headphone response while keeping a midband
            # level reference. Taper the measurement's unreliable band edges.
            inverse = np.clip(reference - measured, -6.0, 6.0) * log_window(10, 20, 15000, 21000)
            fir = minphase(inverse, xp=xp)
            kernel = np.zeros((len(fir), 4))
            kernel[:, 0] = kernel[:, 3] = fir
            shared = fit_native_eq(kernel, FS)
            plugins.insert(1, shared)
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"Cannot build the saved bass profile: {error}") from None
    target = "Universal" if a.universal else "AirPods Max 2"
    name = f"{prefix} ({a.name or target}, {profile})"
    set_eq_gain(plugins, primary["input-gain"] + push)
    write_preset(root, name, plugins)
    print(f"'{name}': saved {profile} tuning"
          + (f", Universal correction designed with {'CPU' if xp is np else 'CUDA'} FFTs." if a.universal else "."))


def render_tight_kick(a, root, push, xp):
    if a.bass_profile:
        return render_bass_profile(a, root, push, xp)
    source = "Blend Atmos Binaural Sub Bass (AirPods Max)"
    eq_only_default = a.universal or a.hp == "AirPods Max 2"
    assets = Path(__file__).resolve().parent / "kick-fix"
    ir_path = assets / "irs" / f"{source}.irs"
    preset_path = assets / "output" / f"{source}.json"
    try:
        sr, original = wavfile.read(ir_path)
        preset = json.loads(preset_path.read_text())["output"]
        gain = float(preset["equalizer#0"]["input-gain"])
        excluded = {"equalizer#0"}
        if eq_only_default:
            excluded.add("multiband_compressor#1")
        elif a.speakers:
            preset["multiband_compressor#1"]["band0"]["makeup"] = 3.3
        tail = [(key, preset[key]) for key in preset["plugins_order"] if key not in excluded]
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise SystemExit(f"Tight Kick needs the Sub Bass reference in {assets}: {error}") from None
    if (sr != FS or original.ndim != 2 or original.shape[1] != 4
            or not np.isfinite(original).all() or not np.any(original)):
        raise SystemExit("Tight Kick needs a finite, non-silent 48 kHz four-channel reference IR")

    base, label, portable = original, "AirPods Max", False
    if a.hp is not None or a.speakers or a.eq:
        base, label, portable = portable_kick_base(a, original, xp)
    kick = (LAG_BANDS >= (100.0 if a.speakers == "laptop" else 31.5)) & (LAG_BANDS <= 125)
    nfft = 1 << max(18, (4 * len(base) - 1).bit_length())
    before = xp.abs(xp.fft.rfft(xp.asarray(base, dtype=xp.float64), nfft, axis=0))
    frequency = xp.fft.rfftfreq(nfft, 1 / FS)
    audible = (frequency >= 20) & (frequency <= 20000)
    # Begin with the reference's low-latency alignment. More resonant target
    # filters can need a longer phase correction to meet the same timing limit.
    for delay in ((None, 16.0, 24.0, 32.0, 48.0, 96.0) if portable else (None,)):
        if delay is None:
            aligned, delay_ms = align_bass(base.astype(float), xp)
        else:
            delay_ms = delay
            aligned = align_portable_kick(base, delay_ms, xp)
        if not np.isfinite(aligned).all():
            raise SystemExit("Tight Kick alignment produced an invalid impulse response")
        after = xp.abs(xp.fft.rfft(xp.asarray(aligned, dtype=xp.float64), nfft, axis=0))
        delta_db = 20 * xp.log10(xp.maximum(after, 1e-12) / xp.maximum(before, 1e-12))
        magnitude_change = float(xp.max(xp.abs(delta_db[audible])))
        kick_lag = float(np.max(np.abs(bass_lag(aligned, xp)[kick])))
        if magnitude_change < 0.3 and kick_lag < (0.4 if portable else 0.5):
            break
    else:
        raise SystemExit(f"Tight Kick reference failed validation: {magnitude_change:.2f} dB "
                         f"magnitude change, {kick_lag:.2f} ms bass lag")

    side_reference = None
    variant = ""
    if a.clear_mids:
        mids = biquad_db("PK", 340.0, -1.0, 0.85) + biquad_db("PK", 1700.0, 1.5, 0.85)
        variant = " Clear Mids"
    elif not a.original_mids:
        # Borrow the speaker curve's 400 Hz cut and 2.5 kHz lift at headphone levels.
        # Keep the broad Galaxy midrange and soften the edge above the presence lift.
        mids = (biquad_db("PK", 300.0, -0.65, 0.9) +
                biquad_db("PK", 400.0, -1.0, 1.0) +
                biquad_db("PK", 1150.0, 1.9, 0.68) +
                biquad_db("PK", 2350.0, 0.45, 1.35) +
                biquad_db("PK", 2500.0, 0.67, 0.9) +
                biquad_db("PK", 3300.0, -0.45, 1.1))
        variant = " Galaxy S26+ Vocals" if a.galaxy_s26_plus else " Galaxy Mids Voice Focus Plus"
    if variant:
        # Apply the same EQ to every path and fade out toward the bass and treble.
        mids *= log_window(150.0, 240.0, 2600.0, 4800.0)
        if not a.clear_mids:
            # Lift the vocal presence band and taper out before the sibilance region.
            mids += biquad_db("PK", 1800.0, 0.7, 0.95) * log_window(700.0, 1100.0, 2400.0, 3400.0)
            # Adapt the laptop's 6 kHz shelf without stacking it across the air band.
            mids += biquad_db("HS", 6000.0, 0.6) * log_window(4000.0, 6400.0, 9000.0, 13000.0)
            # Adapt the laptop's 12 kHz shelf at a lower level, above the presence band.
            mids += biquad_db("HS", 12000.0, 0.75) * log_window(7500.0, 12000.0, 22000.0, 24000.0)
        aligned = kick_convolve(aligned, minphase(mids, 4096, xp), xp)
        if not a.clear_mids:
            # Shape the center signal while preserving the left-minus-right signal.
            side_reference = aligned[:, :2] - aligned[:, 2:]
            if a.galaxy_s26_plus:
                # Notebookcheck's S26+ speaker test shows broad presence near 1.25 kHz
                # and 2–2.5 kHz, then a drop at 4–5 kHz. Temper that contour for headphones.
                voice = sum(biquad_db("PK", *bell) for bell in S26_VOCAL_BELLS)
                voice *= log_window(550.0, 850.0, 4800.0, 6300.0)
            else:
                voice = biquad_db("PK", 1650.0, 0.85, 0.95) * log_window(650.0, 1050.0, 2050.0, 3200.0)
            correction = minphase(voice, 4096, xp)
            correction[0] -= 1.0
            center = 0.5 * kick_convolve(aligned[:, :2] + aligned[:, 2:], correction, xp)
            aligned = np.pad(aligned, ((0, len(correction) - 1), (0, 0)))
            aligned[:, :2] += center
            aligned[:, 2:] += center
        kick_lag = float(np.max(np.abs(bass_lag(aligned, xp)[kick])))
        if kick_lag >= 0.5:
            raise SystemExit(f"{variant.strip()} exceeded the Tight Kick timing limit ({kick_lag:.2f} ms)")

    prefix = "Blend Atmos Binaural Tight Kick" if a.binaural or not portable else "Blend Tight Kick"
    label = a.name or label
    if a.no_limiter:
        label += ", No Limiter"
    elif a.limiter:
        label += ", Limiter"
    name = f"{prefix}{variant} ({label})"
    if a.ir_rate != FS:
        name += f" [{a.ir_rate} Hz]"
    if portable:
        # Bound the discarded signal per output for arbitrary unit-peak stereo input.
        tail_sample_bound = np.cumsum(np.abs(aligned[::-1]), axis=0)
        removable = int(np.searchsorted(np.max(tail_sample_bound[:, :2] + tail_sample_bound[:, 2:], axis=1), 1e-6))
        if removable:
            aligned = aligned[:-removable]

    size = 1 << max(18, (2 * len(aligned) - 1).bit_length())
    response = xp.fft.rfft(xp.asarray(aligned, dtype=xp.float64), size, axis=0)
    magnitude = xp.abs(response)
    peak = float(xp.max(magnitude[:, :2] + magnitude[:, 2:]))
    if not np.isfinite(peak) or peak <= 0:
        raise SystemExit("Tight Kick final filter has no finite stereo output")
    if side_reference is not None:
        # Audit the complex transfer (amplitude and phase), including the FIR trim.
        side = xp.fft.rfft(xp.asarray(side_reference, dtype=xp.float64), size, axis=0)
        if float(xp.max(xp.abs(response[:, :2] - response[:, 2:] - side))) > 1.1e-6:
            raise SystemExit("Tight Kick vocal correction altered the stereo difference signal")
    samples = export_samples(aligned, a.ir_rate, xp)
    compact_eq = None
    if a.universal and not a.binaural and a.galaxy_s26_plus and not a.eq and a.ir_rate == FS:
        compact_eq = compact_universal_eq(samples)
    filters = [compact_eq] if compact_eq is not None else native_filters(samples, a.ir_rate)
    without_limiter = eq_only_default and not a.limiter
    ceiling = preset["limiter#0"]["threshold"]
    if without_limiter:
        tail = [(key, settings) for key, settings in tail if key != "limiter#0"]
        ceiling = min(ceiling, -1.0)
    plugins = filters + tail
    if a.headphone:
        gain = tune_headphone(plugins, a.headphone, rate=a.ir_rate, target_db=bass_target(a), trim=push)
    else:
        gain = min(gain, peak_trim(filters, ceiling, transients=without_limiter)) + push
        set_eq_gain(filters, gain)
    write_preset(root, name, plugins)
    print(f"'{name}': native playback EQ, input {gain:+.1f} dB; reference designed with "
          f"{'CPU' if xp is np else 'CUDA'} FFTs.")
    print(f"Wrote the standalone output preset to {root / 'output'}.")



def build_no_room(a, modes, root, push, tone, harman, dev, label):
    """Direct headphone playback with Blend's tonal EQ on independent ear channels."""
    for mode in modes:
        M = MODES[mode]
        body = biquad_db("LS", 105.0, float(np.clip(a.bass + M["bass"], -6.0, 6.0)), 0.7071)
        # The direct-listening target already contains the broad bass shelf.
        # Keep the additional sub shelf and apply presence equally to both ears.
        db = common_eq_db(a, M, tone) + harman - body
        db += biquad_db("PK", 2500.0, a.vocals + M["vocals"], 0.9)
        firs = [minphase(db + d) for d in dev]
        K = np.zeros((len(firs[0]), 4))
        K[:, 0], K[:, 3] = firs
        # Direct minimum-phase EQ preserves stereo timing with no room delay
        # or crossover whose bass arrival needs to be compensated.
        K = finalize(K)
        name = preset_name(["Blend"], mode, "fidelity", label, no_room=True)
        write_fidelity(root, name, K, push, a.leveler, headphone=a.headphone, target_db=bass_target(a, mode))
    print(f"into {root}. pick the No Room preset in EasyEffects > Presets.")


def build_atmos_binaural(a, modes, levels, root, push, tone, harman, dev, label):
    """Full-volume Atmos Blend tuning & headphone EQ with 100% independent binaural ear channels (zero crossfeed)."""
    needs_reference = any(v != "fidelity" for m in modes for v in selected_levels(m, levels, True))
    Kref = r01_reference(dev) if needs_reference else None
    print(f"binaural Atmos (zero crossfeed, no room, punchy transients), device '{label}', bass +{a.bass:g} dB, vocals +{a.vocals:g} dB")
    for mode in modes:
        M = MODES[mode]
        # Keep full kick-punch body + sub shelves (only partially offset Harman's built-in 2.5 dB bass)
        db = common_eq_db(a, M, tone) + harman - biquad_db("LS", 105.0, 2.5, 0.7071)
        db += atmos_punch_db(M)
        db += biquad_db("PK", 2500.0, a.vocals + M["vocals"], 0.9)
        firs = [minphase(db + d) for d in dev]
        K = np.zeros((len(firs[0]), 4))
        K[:, 0], K[:, 3] = firs
        K = finalize(K)
        write_variants(a, root, K, Kref, mode, levels, ["Blend", "Atmos", "Binaural"], label, push)
    print(f"into {root}. pick the Atmos Binaural preset in EasyEffects > Presets.")


# ---------------------------------------------------------------- main
def parse_mix(text):
    mix = {}
    for part in filter(None, text.replace(" ", "").split(",")):
        if part == "none":
            continue
        k, _, v = part.partition("=")
        if k not in VOICINGS:
            raise SystemExit(f"unknown voicing '{k}'. pick from: {', '.join(VOICINGS)}")
        try:
            weight = float(v or 1)
        except ValueError:
            raise SystemExit(f"invalid weight for '{k}': {v}") from None
        if not np.isfinite(weight):
            raise SystemExit(f"weight for '{k}' must be finite")
        mix[k] = weight
    return mix


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    device = ap.add_mutually_exclusive_group()
    device.add_argument("--hp", help='headphone/IEM model for automatic bass and gain. Uses ASH when available; '
                        'unlisted models can use a local --eq. Use "none" for Universal.')
    device.add_argument("--universal", action="store_true",
                        help="use an uncalibrated stereo output with --tight-kick (alias for --hp none)")
    ap.add_argument("--eq", help="EQ file (AutoEQ/APO/REW) for anything not in the db, or for speakers")
    ap.add_argument("--iem", action="store_true", help="in-ear: add ASH's in-ear compatibility filter")
    ap.add_argument("--over-ear", action="store_true", help="don't treat it as in-ear even if the name says so")
    ap.add_argument("--speakers", choices=["laptop", "desktop"], help="speaker chain instead of headphones")
    ap.add_argument("--laptop-sharp", action="store_true",
                    help="build Laptop Speakers Sharp Tight Kick (requires --speakers laptop)")
    ap.add_argument("--no-room", action="store_true", help="Blend Fidelity tonal and headphone EQ with "
                    "independent left/right channels. Room, width, height and ear-fit controls are inactive.")
    ap.add_argument("--binaural", action="store_true", help="preserve an already-rendered headphone signal. "
                    "With --tight-kick, use the Atmos Binaural Tight Kick reference. "
                    "Optional --hp selects a headphone correction and --eq applies the same user EQ to both ears.")
    ap.add_argument("--binaural-bass", action="store_true", help="use the Fidelity bass response with "
                    "direct left/right playback above the 315 Hz crossover.")
    ap.add_argument("--tight-kick", action="store_true", help="build the saved AirPods tuning, or select a device "
                    "with --universal, --hp, --eq or --speakers (device variants default to Galaxy S26+ Vocals)")
    ap.add_argument("--bass-profile", choices=("combined", "tactile"),
                    help="export a saved Combined Bass listening profile with --tight-kick and "
                    "--universal or --hp 'AirPods Max 2'; includes Galaxy vocals and a peak limiter")
    ap.add_argument("--compute", choices=("auto", "cuda", "cpu"), default="auto",
                    help="Tight Kick offline computation (auto uses CUDA when available). Playback uses EasyEffects.")
    ap.add_argument("--ir-rate", type=int, choices=GRAPH_RATES, default=FS,
                    help="fit native Tight Kick EQ for this graph rate in Hz (default 48000)")
    limiter_options = ap.add_mutually_exclusive_group()
    limiter_options.add_argument("--limiter", action="store_true",
                                 help="add a final limiter to Universal or AirPods Max 2 Tight Kick (default: off)")
    limiter_options.add_argument("--no-limiter", action="store_true",
                                 help="save the limiter-free Universal or AirPods Max 2 preset with 'No Limiter' in its name")
    tight_kick_mids = ap.add_mutually_exclusive_group()
    tight_kick_mids.add_argument("--clear-mids", action="store_true",
                                 help="generate the Clear Mids variant (requires --tight-kick)")
    tight_kick_mids.add_argument("--samsung-mids", action="store_true",
                                 help="explicitly select Galaxy Mids Voice Focus Plus (the default for --tight-kick)")
    tight_kick_mids.add_argument("--galaxy-s26-plus", action="store_true",
                                 help="generate Galaxy S26+ Vocals (requires --tight-kick)")
    tight_kick_mids.add_argument("--original-mids", action="store_true",
                                 help="generate the original Tight Kick tuning (requires --tight-kick)")
    ap.add_argument("--surround", nargs="?", type=float, const=0.65, metavar="AMOUNT",
                    help="build Fidelity Surround for headphones. Fit native stereo effects "
                    "using the front and surround measurements. 0..1 (default strength 0.65).")
    ap.add_argument("--atmos", nargs="?", type=float, const=0.75, metavar="AMOUNT",
                    help="fit a native stereo EQ and crossfeed preset from the measured center, "
                    "surround, and overhead directions (defaults to R32 and Atmos voicing). "
                    "0..1 (default strength 0.75).")
    ap.add_argument("--room", default=None, help="ASH room ID (default R01, or R32 with --atmos)")
    ap.add_argument("--head", default="C1", help="head/measurement variant (C1..C6, see --list-rooms)")
    ap.add_argument("--angle", type=int, default=30, help="virtual stage angle, e.g. 25/30/35/40/45/60")
    ap.add_argument("--mix", default=None, help=f"voicing weights (default {DEFAULT_MIX}, or {ATMOS_MIX} with "
                    f"--atmos); names: {', '.join(VOICINGS)}; 'none' = neutral")
    ap.add_argument("--bass", type=float, default=11.0, help="bass boost in dB: up to 6 as a 105 Hz shelf, the rest as a 65 Hz sub shelf (default 11, about +10 dB at 30-50 Hz)")
    ap.add_argument("--treble", type=float, default=0.0, help="treble shelf at 6 kHz in dB (default 0)")
    ap.add_argument("--vocals", type=float, default=1.0, help="centre-only lift at 2.5 kHz in dB (default 1)")
    ap.add_argument("--smooth", type=float, default=None, help="dB taken off the 3.5 kHz glare zone and the "
                    "top-end sizzle (default 1, or 0 for sharp transients with --atmos)")
    ap.add_argument("--space", type=float, default=None, help="room ambience amount, 0..1.5 (default 1, or 0 anechoic/no-room with --atmos)")
    ap.add_argument("--width", type=float, default=1.0, help="side level, 0.5..1.5 (default 1)")
    ap.add_argument("--direct-bass", type=float, help="dry-bass crossover in Hz (default 100, 0 = room bass)")
    ap.add_argument("--height", type=float, help="Auro-style height on the side ambience, 0..1 (default 0.35, 0 = off)")
    ap.add_argument("--no-align", action="store_true", help="skip bass time alignment in the offline reference model "
                    "(game and voice skip it by default)")
    ap.add_argument("--ear", type=float, default=1.0, help="ear fit, 360 Reality Audio-style: 0.92 small .. 1.08 large "
                    "(default 1 = the measured head)")
    ap.add_argument("--fit", action="store_true", help="also build 'Blend Fit Small Ears' and 'Blend Fit Large Ears' "
                    "to A/B against 'Blend', then rebuild with the --ear you liked")
    ap.add_argument("--modes", default="music", help=f"{','.join(MODES)} or all (default music)")
    ap.add_argument("--levels", help="fidelity (fixed headroom, minimal dynamics), loud (match ASH R01), "
                    "balanced or clean (3 or 9.2 dB below loud), comma list or all. Default: fidelity, "
                    "except game and voice which use their loud dynamics.")
    ap.add_argument("--all", action="store_true", help="every mode at every level (same as --modes all --levels all)")
    ap.add_argument("--leveler", action="store_true", help="add a -16 LUFS volume leveler in front")
    ap.add_argument("--level", type=float, default=0.0, help="trim the selected preset gain in dB. Positive "
                    "values spend headroom and may engage the limiter (default 0).")
    ap.add_argument("--louder", action="store_true", help="same as --level 1.5")
    ap.add_argument("--name", help="label in the preset name instead of the device")
    ap.add_argument("--ee-dir", help="EasyEffects data dir (auto: Flatpak or native)")
    ap.add_argument("--out", help="write standalone JSON under output/ here instead of EasyEffects")
    ap.add_argument("--list-rooms", action="store_true")
    ap.add_argument("--find-hp", metavar="WORDS")
    a = ap.parse_args()

    for key, value in vars(a).items():
        if isinstance(value, float) and not np.isfinite(value):
            ap.error(f"--{key.replace('_', '-')} must be finite")
    if a.direct_bass is not None and not 0 <= a.direct_bass < FS / 2:
        ap.error(f"--direct-bass must be between 0 and {FS // 2} Hz (exclusive at the top)")
    if a.ear <= 0 or a.width < 0 or (a.space is not None and a.space < 0):
        ap.error("--ear must be positive and --width and --space must be nonnegative")
    if a.surround is not None and (a.speakers or not 0 <= a.surround <= 1):
        ap.error("--surround requires headphones and a strength between 0 and 1")
    if a.atmos is not None and (a.speakers or not 0 <= a.atmos <= 1):
        ap.error("--atmos requires headphones and a strength between 0 and 1")
    if a.atmos is not None and a.surround is not None:
        ap.error("use either --atmos or --surround, not both")
    if a.binaural_bass and (a.speakers or a.surround is not None or a.atmos is not None or a.binaural):
        ap.error("use --binaural-bass by itself to select this headphone signal path")
    if a.no_room and (a.speakers or a.surround is not None or a.atmos is not None or a.binaural or a.binaural_bass):
        ap.error("--no-room selects a direct headphone signal path")
    if a.name and (Path(a.name).name != a.name or a.name in (".", "..")):
        ap.error("--name must be a preset label without path separators")
    root = Path(a.out).expanduser() if a.out else ee_dir(a.ee_dir)
    push = a.level + (1.5 if a.louder else 0.0)
    if a.compute != "auto" and not a.tight_kick:
        ap.error("--compute applies to --tight-kick")
    if a.ir_rate != FS and not a.tight_kick:
        ap.error("--ir-rate applies to --tight-kick")
    if a.bass_profile and not a.tight_kick:
        ap.error("--bass-profile requires --tight-kick")
    if a.universal:
        if not a.tight_kick:
            ap.error("--universal requires --tight-kick")
        a.hp = "none"
    if a.tight_kick and not a.speakers:
        if a.hp:
            model = re.sub(r"[\s_-]+", "", a.hp.casefold()).removeprefix("apple")
            a.hp = {"airpodsmax": "AirPods Max", "airpodsmax2": "AirPods Max 2"}.get(model, a.hp)
        a.universal = a.hp.casefold() == "none" if a.hp is not None else bool(a.eq)
    if (a.limiter or a.no_limiter) and not (a.tight_kick and (a.universal or a.hp == "AirPods Max 2")):
        ap.error(f"{'--limiter' if a.limiter else '--no-limiter'} requires Universal or AirPods Max 2 Tight Kick")
    if a.laptop_sharp:
        if a.speakers != "laptop":
            ap.error("--laptop-sharp requires --speakers laptop")
        supported = {"speakers", "laptop_sharp", "name", "level", "louder", "out", "ee_dir"}
        for key, value in vars(a).items():
            if key not in supported and value != ap.get_default(key):
                ap.error(f"--{key.replace('_', '-')} does not apply to Laptop Speakers Sharp")
        return build_laptop_sharp(a, root, push)
    if a.clear_mids and not a.tight_kick:
        ap.error("--clear-mids requires --tight-kick")
    if a.samsung_mids and not a.tight_kick:
        ap.error("--samsung-mids requires --tight-kick")
    if a.galaxy_s26_plus and not a.tight_kick:
        ap.error("--galaxy-s26-plus requires --tight-kick")
    if a.original_mids and not a.tight_kick:
        ap.error("--original-mids requires --tight-kick")
    if a.tight_kick:
        if a.bass_profile:
            if a.speakers or not (a.universal or a.hp == "AirPods Max 2"):
                ap.error("--bass-profile requires --universal or --hp 'AirPods Max 2'")
            supported = {"tight_kick", "bass_profile", "universal", "hp", "compute",
                         "out", "ee_dir", "level", "louder", "name", "galaxy_s26_plus"}
            for key, value in vars(a).items():
                if key not in supported and value != ap.get_default(key):
                    ap.error(f"--{key.replace('_', '-')} does not apply to the saved bass profile")
            return build_tight_kick(a, root, push)
        if a.binaural and a.speakers:
            ap.error("--binaural with --tight-kick requires headphones")
        if a.hp is not None and a.speakers:
            ap.error("choose one Tight Kick target using --hp, --universal or --speakers")
        if a.hp is not None and not a.hp.strip():
            ap.error("--hp needs a model name or 'none'")
        if (a.hp is not None or a.speakers or a.eq) and not (a.clear_mids or a.original_mids or a.samsung_mids):
            a.galaxy_s26_plus = True
        supported = {"tight_kick", "clear_mids", "samsung_mids", "galaxy_s26_plus", "original_mids",
                     "out", "ee_dir", "name", "level", "louder", "hp", "eq", "speakers", "universal", "compute", "ir_rate",
                     "limiter", "no_limiter", "binaural"}
        for key, value in vars(a).items():
            if key not in supported and value != ap.get_default(key):
                ap.error(f"--{key.replace('_', '-')} does not apply to the saved Tight Kick tuning")
        return build_tight_kick(a, root, push)
    if a.binaural and a.atmos is None:
        supported = {"binaural", "hp", "eq", "name", "level", "louder", "out", "ee_dir"}
        for key, value in vars(a).items():
            if key not in supported and value != ap.get_default(key):
                ap.error(f"--{key.replace('_', '-')} does not apply to an already-rendered headphone signal")
        return build_binaural(a, root, push)
    if a.all:
        a.modes, a.levels = "all", "all"
    modes = list(MODES) if a.modes == "all" else [m.strip() for m in a.modes.split(",") if m.strip()]
    for m in modes:
        if m not in MODES:
            raise SystemExit(f"unknown mode '{m}'. pick from: {', '.join(MODES)}")
    levels = None
    if a.levels is not None:
        levels = list(LEVELS) if a.levels == "all" else [v.strip() for v in a.levels.split(",") if v.strip()]
        if not levels or any(v not in LEVELS for v in levels):
            ap.error(f"choose at least one level from {', '.join(LEVELS)}")
    if a.surround is not None or a.binaural_bass:
        if levels is None:
            levels = ["fidelity"]
        if "fidelity" not in levels:
            ap.error("this headphone signal path requires the fidelity level")
    if not modes:
        ap.error("choose at least one mode")
    if a.no_room:
        if levels is not None and levels != ["fidelity"]:
            ap.error("--no-room builds the fidelity level")
        levels = ["fidelity"]
        spatial = ("room", "head", "angle", "space", "width", "direct_bass", "height", "ear", "fit")
        if any(getattr(a, key) != ap.get_default(key) for key in spatial):
            print("  No Room applies tonal and headphone EQ. Room, width and ear-fit settings are inactive.")
    if a.space is None:
        a.space = 0.0 if a.atmos is not None else 1.0
    if a.smooth is None:
        a.smooth = 0.0 if a.atmos is not None else 1.0
    mix_text = a.mix if a.mix is not None else (ATMOS_MIX if a.atmos is not None else DEFAULT_MIX)
    mix = parse_mix(mix_text)

    if a.speakers:
        return build_speakers(a, modes, levels, root, push)

    files = index()
    rooms = room_files(files)
    if a.list_rooms:
        for r in sorted(rooms, key=lambda s: int(s[1:])):
            nm, rt = ROOMS.get(r, ("?", "?"))
            print(f"{r}  {nm:40s} RT60 {rt:>9s} s   heads: {' '.join(sorted(rooms[r]))}")
        return
    models = hp_models(files)
    if a.find_hp:
        q = a.find_hp.lower().replace("_", " ").split()
        hits = sorted(b for b in models if all(w in pretty(b).lower() for w in q)
                      or "".join(q) in pretty(b).lower().replace(" ", ""))
        for b in hits:
            print(pretty(b) + ("" if list(models[b]) == ["-"] else f"   (samples: {', '.join(sorted(models[b]))})"))
        print(f"{len(hits)} match(es)", file=sys.stderr)
        return

    direct_ears = a.no_room or (a.binaural and a.atmos is not None)
    default_room = "R32" if a.atmos is not None else "R01"
    room = (a.room or default_room).upper()
    if not direct_ears and room not in rooms:
        raise SystemExit(f"no room {room}. see --list-rooms")
    head = a.head.upper()
    if not direct_ears and head not in rooms[room]:
        raise SystemExit(f"{room} has heads {', '.join(sorted(rooms[room]))}")

    # device correction (per ear)
    hp_query = a.hp if a.hp is not None else ("none" if a.eq else "airpods max")
    dev = [np.zeros(len(F)), np.zeros(len(F))]
    label, iem = "no correction", False
    a.headphone, path, factory = headphone_profile(hp_query, a.eq, models)
    if path:
        dev = headphone_correction(path)
        label = a.headphone if path == APPLE_CORRECTION else a.headphone.split(" ", 1)[-1]
        iem = bool(IEM_WORDS.search(a.headphone))
    elif a.headphone != "Universal":
        label = a.headphone
    if factory:
        delta = eq_file_db(factory)
        dev = [d + delta for d in dev]
    if a.eq:
        eqd = eq_file_db(a.eq)
        dev = [d + eqd for d in dev]
        if label == "no correction":
            label = re.sub(r"(?i)[\s_-]*(parametric|graphic)?[\s_-]*eq$", "", Path(a.eq).stem).strip(" _-") or "custom EQ"
            iem = bool(IEM_WORDS.search(label))
    iem = (iem or a.iem) and not a.over_ear
    if iem and not direct_ears:
        sr, c = fetch("Compatibility_Filters/FIRs_Stereo/Compatibility_In-Ear_Headphones.wav")
        dev = [d + mag_db(c[:, e % c.shape[1]], sr) for e, d in enumerate(dev)]
        print(f"  treating '{label}' as in-ear (ASH compatibility filter on; --over-ear to skip)")
    label = a.name or label

    sr, hm = fetch("Additional_Filters/FIRs_Stereo/Diffuse-Field_Target_to_Harman_Target.wav")
    harman = mag_db(hm[:, 0], sr)
    harman -= np.mean(harman[(F >= 500) & (F <= 2000)])
    tone = tone_db(mix) if mix else np.zeros(len(F))
    if a.no_room:
        return build_no_room(a, modes, root, push, tone, harman, dev, label)
    if a.binaural and a.atmos is not None:
        return build_atmos_binaural(a, modes, levels, root, push, tone, harman, dev, label)

    # the measured room + head, at the chosen angle
    if a.angle == 30:
        B = to48(*fetch(rooms[room][head]))
    else:
        pl, pr = direction_paths(room, head, a.angle)
        if pl not in files or pr not in files:
            angs = sorted({int(m[1]) for p in files
                           for m in [re.search(rf"BRIRs/{room}/BRIR_{room}_{head}_E0_A(\d+)\.wav$", p)] if m})
            raise SystemExit(f"{room} {head} has angles: {', '.join(map(str, angs))}")
        B = load_direction_pair([pl, pr])

    needs_reference = any(v != "fidelity" for m in modes for v in selected_levels(m, levels, a.atmos is not None))
    Kref = r01_reference(dev) if needs_reference else None
    tags = [t for t in (room if room != default_room else "", head if head != "C1" else "",
                        f"{a.angle}deg" if a.angle != 30 else "") if t]
    print(f"room {room} {head} ±{a.angle}°, device '{label}', mix {mix or 'neutral'}, bass +{a.bass:g} dB, "
          f"vocals +{a.vocals:g} dB, space {a.space:g}"
          + (f", atmos {a.atmos:g}" if a.atmos is not None else ""))
    B = fit_ears(B, a.ear)
    rear = fit_ears(surround_pair(files, room, head), a.ear) if a.surround else None
    response = surround_response(rear, dev) if rear is not None else None
    atmos_raw = atmos_layout(files, room, head) if a.atmos is not None else None
    atmos = fit_atmos_layout(atmos_raw, a.ear) if atmos_raw is not None else None
    head_prefix = ["Blend", "Atmos"] if a.atmos is not None else ["Blend"]
    for mode in modes:
        M = MODES[mode]
        K, _ = build_kernel(a, M, B, tone, harman, dev, atmos=atmos)
        write_variants(a, root, K, Kref, mode, levels, head_prefix + tags, label, push, rear=response)
    if a.fit:          # 360 Reality Audio-style personalisation, but with an instant A/B (Sony's app can't)
        M = MODES["music"]
        ref = build_kernel(a, M, B, tone, harman, dev, atmos=atmos)[0]
        for tag, e in (("Fit Small Ears", 0.92), ("Fit Large Ears", 1.08)):
            K, _ = build_kernel(a, M, fit_ears(B, e), tone, harman, dev, atmos=fit_atmos_layout(atmos_raw, e))
            K = hold_timbre(K, ref)
            response = surround_response(fit_ears(rear, e), dev) if rear is not None else None
            write_variants(a, root, K, Kref, "music", levels, head_prefix + tags + [tag], label, push, rear=response)
    print(f"into {root}. pick them in EasyEffects > Presets.")


def fit_atmos_layout(layout, e):
    if layout is None or abs(e - 1.0) < 1e-4:
        return layout
    return {k: (fit_ears(v, e) if v is not None else None) for k, v in layout.items()}


def centre_db(K):
    """perceived (frequency-dependent window) response of the centre image, 1/3 octave, on GRID"""
    return smooth_grid_db(fdw(np.stack([K[:, 0] + K[:, 2], K[:, 1] + K[:, 3]], 1)), 3)


def side_db(K):
    """perceived response of the side (wide) image, 1/3 octave, on GRID"""
    return smooth_grid_db(fdw(np.stack([K[:, 0] - K[:, 2], K[:, 1] - K[:, 3]], 1)), 3)


def hold_timbre(K, ref):
    """give K the centre and side timbre (1/3 octave, perceived) of ref, so a fit version differs only in the
    direction cues"""
    hm = minphase(grid_to_f(np.clip(centre_db(ref) - centre_db(K), -6, 6)), 4096)
    hs = minphase(grid_to_f(np.clip(side_db(ref) - side_db(K), -6, 6)), 4096)
    mL, mR = fftconvolve(K[:, 0] + K[:, 2], hm) / 2, fftconvolve(K[:, 1] + K[:, 3], hm) / 2
    sL, sR = fftconvolve(K[:, 0] - K[:, 2], hs) / 2, fftconvolve(K[:, 1] - K[:, 3], hs) / 2
    return finalize(np.stack([mL + sL, mR + sR, mL - sL, mR - sR], 1))


def atmos_punch_db(M):
    """Dolby Atmos LFE & crisp transient clarity: tight 75 Hz chest punch, -1.5 dB mud scoop at 220 Hz,
    sharp kick/detail snap at 4 kHz, and airy +2.5 dB high shelf from 6.5 kHz."""
    if M["dyn"] == "voice":
        return np.zeros(len(F))
    return (biquad_db("PK", 75.0, 3.0, 1.1)
            + biquad_db("PK", 220.0, -1.5, 1.2)
            + biquad_db("PK", 4000.0, 3.0, 1.2)
            + biquad_db("HS", 6500.0, 2.5, 0.7))


def common_eq_db(a, M, tone):
    """Tone blend and user shelves shared by room and direct headphone playback."""
    common = M["tone"] * tone + bass_db(a.bass + M["bass"])
    common = common + biquad_db("HS", 6000.0, a.treble, 0.7071)
    common = common + biquad_db("PK", 3500.0, -a.smooth, 0.7) + biquad_db("HS", 9000.0, -a.smooth, 0.7071)
    for kind, f0, g, q in M["eq"]:
        common = common + biquad_db(kind, f0, g, q)
    return common


def build_kernel(a, M, B, tone, harman, dev, atmos=None):
    """one mode's true-stereo kernel, device correction included; returns it and the latency the bass
    alignment adds (ms)"""
    use_atmos = atmos is not None and M["style"] == "immersive"
    style_key = "atmos" if use_atmos else M["style"]
    st = STYLES[style_key]
    if st is not None:
        st = dict(st, **({"centre": M["centre"]} if "centre" in M else {}))
        if "height" in st and a.height is not None:
            st["height"] = a.height
    common = common_eq_db(a, M, tone)
    if M["style"] != "immersive":     # body already comes from the Harman target / the room: add only the sub
        common = common - biquad_db("LS", 105.0, float(np.clip(a.bass + M["bass"], -6.0, 6.0)), 0.7071)
    fc = 0.0
    if st is None:                                    # stereo: no room, Harman target for plain stereo
        K = np.zeros((8, 4))
        K[0, 0] = K[0, 3] = 1.0
        common = common + harman
        if a.width != 1 or M["width"] != 1:
            K = render(K, dict(early=1, mid=1, late=1, tail=None, centre=1), 1.0, a.width * M["width"], 0.0)
    else:
        cmix = (0.85 if M["dyn"] == "voice" or M.get("centre", 1.0) < 0.7 else 0.65) * (a.atmos or 0.0)
        K = render(B, st, a.space * M["space"], a.width * M["width"], a.vocals + M["vocals"],
                   center=atmos.get("center") if use_atmos else None, center_mix=cmix if use_atmos else 0.0)
        fc = st["direct_bass"] if a.direct_bass is None else a.direct_bass
        if fc > 0:
            K = direct_bass(K, B, fc, a.width * M["width"])
            common = common + bass_fit(K)
        else:
            common = common + bass_compensation(B, K)
        if use_atmos:
            K = add_atmos_array(K, atmos, a.atmos, space=a.space * M["space"])
            common = common + atmos_punch_db(M)
    firs = [minphase(common + d) for d in dev]
    K = np.stack([fftconvolve(K[:, i], firs[(0, 1, 0, 1)[i]]) for i in range(4)], 1)
    lat = 0.0
    if M.get("align") and not a.no_align:
        K, lat = align_bass(K)
    return finalize(K), lat


def preset_name(head, mode, lvl, label, surround=False, binaural_bass=False, no_room=False):
    level_name = "Binaural Fidelity Bass" if binaural_bass else LEVELS[lvl][0]
    words = list(head) + ([mode.capitalize()] if mode != "music" else []) + ([level_name] if level_name else [])
    if surround:
        words.append("Surround")
    if no_room:
        words.append("No Room")
    return " ".join(words) + f" ({label})"


def selected_levels(mode, levels, atmos=False):
    if levels is not None:
        return levels
    return ["loud"] if atmos or mode in ("game", "voice") else ["fidelity"]


def write_variants(a, root, K, ref, mode, levels, head, label, push, rear=None):
    M = MODES[mode]
    choices = selected_levels(mode, levels, a.atmos is not None)
    spatial = not (a.speakers or a.binaural or a.binaural_bass) and (M["style"] != "stereo" or rear is not None)
    room = spatial and a.space > 0 and (M["space"] > 0 or rear is not None)
    strength = a.atmos or a.surround or 0.0
    headphone = None if a.speakers else a.headphone
    target_db = bass_target(a, mode) if headphone else 5.0
    if "fidelity" in choices:
        name = preset_name(head, mode, "fidelity", label, a.surround is not None, a.binaural_bass)
        write_fidelity(root, name, K, push, a.leveler, rear, a.surround or 0.0, a.binaural_bass,
                       spatial=spatial, room=room, strength=strength, headphone=headphone, target_db=target_db)
    legacy = [v for v in choices if v != "fidelity"]
    if not legacy:
        return
    laptop = a.speakers == "laptop"
    # In --atmos (except voice), skip front/lookahead bass compressors so kick drums and LFE slam at full impact.
    punchy_atmos = a.atmos is not None and M["dyn"] != "voice"
    dyn_mode = "none" if punchy_atmos else M["dyn"]
    use_leveler = False if punchy_atmos else M["lev"]
    use_guarded = False if (laptop or punchy_atmos) else True
    offsets = [push + LEVELS[v][1] for v in legacy]
    if punchy_atmos:
        results = punchy_level(K, ref, offsets=offsets)
    else:
        results = level(K, ref, dyn_mode, use_leveler, guarded=use_guarded, offsets=offsets,
                        extra=3.0 if laptop else 0.0)
    filters = native_filters(K, spatial=spatial, room=room, surround=strength)
    # Loudness matching the old room response can drive the limiter continuously.
    # Preserve the selected level offsets after allowing for the actual native filters.
    clean_gain = peak_trim(filters, -2.0) if not headphone else None
    for v, (gain, _), offset in zip(legacy, results, offsets):
        name = preset_name(head, mode, v, label)
        if not headphone:
            gain = min(gain, clean_gain + offset)
            set_eq_gain(filters, gain)
        plugins = chain(a, dyn_mode, copy.deepcopy(filters) if headphone else filters,
                        guarded=use_guarded, leveler=use_leveler)
        if punchy_atmos:
            # Keep the native filters directly in front of the fast peak limiter.
            plugins = [(k, cfg) for k, cfg in plugins if k != "loudness#0"]
            for k, cfg in plugins:
                if k == "limiter#0":
                    cfg.update({"threshold": -0.5, "lookahead": 2.0, "attack": 1.0, "release": 30.0})
        if headphone:
            gain = tune_headphone(plugins, headphone, target_db=target_db, trim=push,
                                  max_input=gain - offset, level_offset=LEVELS[v][1])
        write_preset(root, name, plugins)
        print(f"    '{name}': native EQ input {gain:+.1f} dB")


def build_laptop_sharp(a, root, push):
    """Use the Sharp speaker chain with a low-bass roll-off and aligned kick."""
    name = a.name or "Blend Laptop Speakers Sharp Tight Kick"
    rumble = copy.deepcopy(VOICE_BLOCKS["filter#0"])
    rumble.update({"quality": 0.7071, "slope": "x1"})

    compressor = p_leveler()
    compressor.update({"threshold": -30.0, "ratio": 3.0, "knee": -6.0,
                       "attack": 20.0, "release": 250.0, "dry": 0.0,
                       "wet": 20 * np.log10(0.25), "hpf-mode": "Off"})
    compressor["sidechain"]["reactivity"] = 20.0

    eq = (biquad_db("PK", 150.0, 2.0, 1.0) +
          biquad_db("PK", 400.0, -3.0, 1.0) +
          biquad_db("PK", 2500.0, 2.5, 0.9) +
          biquad_db("HS", 6000.0, 4.0) +
          biquad_db("HS", 12000.0, 3.0) +
          biquad_db("HP", 100.0))
    # Add weight around the kick while leaving the frequencies below 65 Hz
    # and the clarity EQ above 280 Hz outside the new boost.
    eq += biquad_db("PK", 125.0, 1.65, 1.05) * log_window(65.0, 95.0, 160.0, 280.0)
    mono = minphase(eq, 8192)
    kernel = np.zeros((len(mono), 4))
    kernel[:, 0] = kernel[:, 3] = mono
    kernel, _ = align_bass(kernel)

    limiter = p_limiter()
    limiter.update({"input-gain": -3.0, "release": 80.0})
    filters = native_filters(kernel)
    set_eq_gain(filters, min(0.0, peak_trim(filters, -2.0)) + push)
    plugins = [("filter#0", rumble), ("compressor#0", compressor), *filters, ("limiter#0", limiter)]
    write_preset(root, name, plugins)
    print(f"Wrote '{name}' with native speaker EQ to {root}.")


def build_speakers(a, modes, levels, root, push):
    laptop = a.speakers == "laptop"
    db = biquad_db("HP", 100.0 if laptop else 20.0, 0, 0.7071)        # keep fundamentals off tiny drivers
    if not laptop:
        db = db + bass_db(a.bass * 0.6)
    if a.treble:
        db = db + biquad_db("HS", 6000.0, a.treble, 0.7071)
    if a.eq:
        db = db + eq_file_db(a.eq)
    eq = minphase(db, 8192)
    w = a.width
    K = finalize(np.stack([0.5 * (1 + w) * eq, 0.5 * (1 - w) * eq, 0.5 * (1 - w) * eq, 0.5 * (1 + w) * eq], 1))
    label = a.name or (a.speakers + (f", {Path(a.eq).stem}" if a.eq else ""))
    bypass = np.array([[1.0, 0.0, 0.0, 1.0]])            # speakers: at least as loud as no EasyEffects at all
    for mode in modes:
        write_variants(a, root, K, bypass, mode, levels, ["Blend", "Speakers"], label, push)
    print(f"into {root}. pick them in EasyEffects > Presets.")


if __name__ == "__main__":
    main()

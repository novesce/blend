# Audio data and credits

Blend's Swift code, tests and project-authored preset settings use GPL-3.0-only. The acoustic data have their own terms. [Software license](LICENSE)

The GUI links the **swift-adwaita** library by Sergey Armodin, distributed under the MIT license. [Project](https://github.com/makoni/swift-adwaita) · [License notice](LICENSES/swift-adwaita-MIT.txt)

## Bundled audio data

| File | Origin and use | Terms |
| --- | --- | --- |
| `data/voicings.json` | Eight tonal response curves prepared for Blend. Sources and processing are described below. | CC BY-NC-SA 4.0 for the distributed measurement adaptations |
| `kick-fix/irs/Blend Atmos Binaural Sub Bass (AirPods Max).irs` | Blend's four-path, 48 kHz reference filter. It combines the AirPods Max correction and target from the ASH Listening Set with Blend's voicing, EQ and sub-bass tuning. Tight Kick uses this file as an offline design reference for the native EQ. The generated JSON contains the playback settings. | CC BY-NC-SA 4.0 |
| `data/HpCF_Apple_AirPods_Max__Average.wav` | Shanon Pearce’s [ASH Listening Set average AirPods Max correction](https://github.com/ShanonPearce/ASH-Listening-Set/blob/7fc08bb03f50bf3f8a9f34d962adceb2dd0ca60a/HpCFs/FIRs_Stereo/Apple/HpCF_Apple_AirPods_Max__Average.wav), bundled unchanged. Blend inverts its smoothed magnitude during generation to remove the headphone-specific correction from the Universal Atmos Binaural Tight Kick preset. | [CC BY-NC-SA 4.0](https://github.com/ShanonPearce/ASH-Listening-Set#license) |
| `data/elevation.json` | An elevation cue derived from Bill Gardner and Keith Martin's KEMAR measurements. | MIT Media Laboratory's KEMAR data notice |
| AirPods and Universal Combined Bass and Combined Bass Tactile JSON files in `presets/` | Saved native EQ derived from the AirPods reference and Galaxy vocal tuning. Blend simplified the shared bass filters, adjusted the deep-bass and kick bands, added body around 125 Hz, controlled the shoulder near 245 Hz, and set playback gain and peak limiting during listening tests. Tactile adds broad EQ adjustments at 105 Hz, 270 Hz and 3.3 kHz. Universal adds a midband-normalized inverse of the ASH AirPods correction, limited and tapered at the measurement edges. | CC BY-NC-SA 4.0 for the adapted measurement response |

CC BY-NC-SA 4.0 permits sharing and adaptation for noncommercial purposes with attribution. When sharing adapted material, retain the credits, identify your changes, link the license, and observe its share-alike terms. [License text](LICENSES/CC-BY-NC-SA-4.0.txt) · [Creative Commons license summary](https://creativecommons.org/licenses/by-nc-sa/4.0/)

### Voicing curves

Blend's `atmos`, `sonic`, `dts`, `gsx`, `sbx` and `waves` tables summarize measurements of the corresponding HeSuVi headphone-renderer captures. The `apple` table uses a measurement of Apple's spatial renderer in Logic Pro and the AirPods Max response derived from ASH's headphone correction. Blend compared the frontal stereo response to a reference based on ASH room R01, smoothed it over one-third octave, limited the gain to ±6 dB and faded the ends of the audible range. The distributed tables contain rounded dB values at one-sixth-octave intervals. HeSuVi, Apple and the other product names identify the measurement sources. [HeSuVi](https://sourceforge.net/projects/hesuvi/) · [ASH Listening Set, Shanon Pearce and contributors](https://github.com/ShanonPearce/ASH-Listening-Set)

The `kef` table derives from Amir Majidimehr's Klippel NFS measurement of the KEF LS50 Meta for Audio Science Review, published through Pierre Aubert's Spinorama. Blend smoothed the listening-window curve over one-third octave, normalized its level, and tapered the low and high ends. [Original measurement](https://www.audiosciencereview.com/forum/index.php?threads/kef-ls50-meta-review-speaker.25574/) · [Spinorama measurement](https://www.spinorama.org/speakers/KEF%20LS50%20Meta/ASR/index_asr.html) · [Spinorama data terms](https://www.spinorama.org/docs/05_faq.html)

### Elevation cue

Bill Gardner and Keith Martin, MIT Media Laboratory, measured the KEMAR dummy head in 1994. Blend used the normal-pinna measurements distributed through libmysofa, compared +30° and 0° elevation at ±30° azimuth across both ears, and smoothed the difference over half an octave. The MIT Media Laboratory data notice asks users to cite the authors in research and commercial applications. [Original KEMAR data notice](LICENSES/MIT-KEMAR-data.txt) · [libmysofa's copy](https://github.com/hoene/libmysofa/blob/main/tests/LICENSE.MIT_KEMAR_pinnae)

## Downloaded measurements

Room and measured-headphone modes can fetch room responses, headphone corrections, compatibility filters and a target filter from Shanon Pearce's ASH Listening Set. ASH specifies CC BY-NC-SA 4.0 by default and identifies the sources of its room measurements. When sharing filters derived from these data, consult the terms for the specific measurements you used. The same applies to calibration data you supply yourself. [ASH license](https://github.com/ShanonPearce/ASH-Listening-Set#license) · [Original room measurement credits](https://github.com/ShanonPearce/ASH-Listening-Set/wiki/Room-and-Measurement-Summary)

# Blend

> **Blend has moved to [Swift Audio](https://github.com/novesce/swift-audio).** Visit the new repository for installation instructions, updates, and issue reports.

Blend is a Swift audio preset designer for Linux. Its Adwaita desktop app and command-line tool share one generator for self-contained EasyEffects output presets. Each JSON file contains its EQ, stereo, and dynamics settings. Import a preset directly into EasyEffects, or build one for your headphones or room. [Quick start](#quick-start-on-arch-linux-or-cachyos) · [Preset commands](#choosing-a-preset)

Try **Combined Bass** for the finished AirPods Max 2 tuning. It brings together the firmer kick, deep thump, heavier punch and fuller bass body developed in the listening profiles, with the Galaxy S26+ vocals. [Download Combined Bass](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass).json>) · [What is combined](#combined-bass-for-airpods-max-2)

**Combined Bass Tactile** adds a firmer kick pulse and a subtle lift to percussion and plucked-note attacks. [Download Tactile](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass Tactile).json>) · [Tactile settings](#combined-bass-tactile)

Both tunings also have **Universal** versions for uncalibrated stereo headphones and IEMs. [Universal Combined Bass](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (Universal, Combined Bass).json>) · [Universal Tactile](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (Universal, Combined Bass Tactile).json>) · [Build the saved profiles](#universal-combined-bass-and-tactile)

In EasyEffects 8.2.9 or newer, open **Output → Presets** and import one of these presets for uncalibrated stereo outputs. [Universal Tight Kick with S26+ vocals](<presets/Blend Tight Kick Galaxy S26+ Vocals (Universal).json>) · [Atmos Binaural Tight Kick with S26+ vocals](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (Universal).json>) · [Atmos](<presets/Blend Atmos (no correction).json>) · [Fidelity Surround](<presets/Blend Fidelity Surround (no correction).json>)

### Tight Kick bass

Listen to a kick over a sustained synth bass. Ideally you can feel the weight of the bass note and still pick out the front edge of each drum hit. The native EQ follows the bass contour of the Tight Kick reference. Its minimum-phase filters have their own timing, so drum attacks can differ from the former phase-aligned impulse. Headphone Tight Kick presets shape the low end with fixed EQ during playback. Universal and AirPods Max 2 default to limiter-free playback. The laptop preset puts the punch around 125–150 Hz, where small speakers have a better chance of reproducing it.

### Galaxy S26+ Vocals

On a track with a centered lead vocal and wide guitars, listen for how easily you can follow the words when the guitars come in. Inspired by the Galaxy S26+ speaker response, Blend gives the center a gentle lift around 1.25 and 2.3 kHz and eases back around 4.2 kHz. The adjustment follows whatever the left and right channels have in common, so a centered snare gets some of that shaping too. [S26+ speaker measurements](https://www.notebookcheck.net/Will-the-Exynos-2600-save-the-unwanted-flagship-Samsung-Galaxy-S26-review.1272005.0.html#c15994743)

For the vocals on their own, import **Blend Galaxy S26+ Vocals (Universal EQ)** into the EasyEffects **Output** presets. It uses three Mid-Side Equalizer bands and a 8.2 dB input trim. The full Universal Tight Kick preset includes the blended Atmos, Apple, Sonic, KEF, GSX, and DTS tonal curves. [Vocal-only EQ preset](<presets/Blend Galaxy S26+ Vocals (Universal EQ).json>) · [Voicing measurements](THIRD_PARTY.md#voicing-curves)

### Spatial audio on headphones

**Fidelity Surround** and **Atmos** use the selected room and headphone measurements during generation. Blend fits native EQ to the center and side response and uses crossfeed where the measurement shows sound arriving at the opposite ear. For room-enabled presets, fixed reflections approximate the early ambience. The original ear-specific impulse timing, diffuse decay, and individual overhead source positions cannot be reproduced exactly by these controls. [ASH Listening Set](https://github.com/ShanonPearce/ASH-Listening-Set)

**Tight Kick** keeps the room ambience in the recording. **Atmos** defaults to dry playback. For a game or player that already renders binaural audio, `--binaural` preserves the two ear channels. Match listening levels when comparing presets.

## Quick start on Arch Linux or CachyOS

Install the Swift toolchain from the AUR with yay, then check the compiler version. Blend requires Swift 6.3 or newer. [swift-bin on the AUR](https://aur.archlinux.org/packages/swift-bin)

```bash
yay -S swift-bin
swift --version
```

Install the development libraries and audio plugins, then build Blend. The first build downloads the pinned Swift Adwaita binding. On an existing PipeWire desktop, keep using your current PipeWire packages.

```bash
sudo pacman -S --needed base-devel git curl pkgconf libadwaita gtksourceview5 easyeffects lsp-plugins-lv2 calf
git clone https://github.com/novesce/blend.git
cd blend
make build
.build/release/blend-gui
```

In **Blend**, select a preset in the library. **Install** adds it to EasyEffects. **Apply** also loads it for listening. Use **Designer** to generate a headphone or speaker preset. For a command-line build of Universal Tight Kick, run:

```bash
.build/release/blend-audio --tight-kick --universal
```

To add Blend to your application menu and install both commands for your account:

```bash
make install PREFIX="$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"
```

Add the PATH line to your shell startup file if your distribution doesn't already include that directory. New audio setups need PipeWire audio, a session manager such as WirePlumber, and the PulseAudio compatibility server for PulseAudio applications. [Arch PipeWire guide](https://wiki.archlinux.org/title/PipeWire)

Start EasyEffects, open its **Output** presets and select **Blend Tight Kick Galaxy S26+ Vocals (Universal)**. To load it from a terminal while EasyEffects is running:

```bash
easyeffects -l 'Blend Tight Kick Galaxy S26+ Vocals (Universal)'
easyeffects -a output
```

To update an older Universal preset, rerun the generator and reload the preset. If playback clicks or goes silent, try the vocal EQ preset above with the same track. If the issue persists with EasyEffects bypassed, check the output device and its PipeWire stream.

Choose your physical headphones or speakers as the system output. Play a song and check that the app appears in the EasyEffects output player list. `wpctl status` shows the devices and streams. To reuse a preset on reconnect, associate it with the device and port in EasyEffects' preset autoload settings. Enable EasyEffects at login if you want it processing from the start of each session.

For Bluetooth headphones, systems that still need Bluetooth support can install and start BlueZ. Pair the device and select its stereo playback profile in your desktop sound settings.

```bash
sudo pacman -S --needed bluez bluez-utils
sudo systemctl enable --now bluetooth.service
```

### Optional Arch package

To install the `blend-audio` command with pacman, build the included VCS package as your normal user. From the root of the clone:

```bash
sudo pacman -S --needed base-devel
(cd packaging/arch && makepkg -si)
blend-audio --tight-kick --universal
```

The package builds from the GitHub repository. It includes the reference filters, both Arctis Nova Pro Wireless correction files, data credits, and license texts. The bundled presets appear under **Output → Community Presets** in EasyEffects 8.2.9 or newer.

## Choosing a preset

These commands use the installed CLI. From a source checkout, use `.build/release/blend-audio` after running `make build`.

| Output or mix | Command |
| --- | --- |
| AirPods Max 2 with Tight Kick and Galaxy S26+ Vocals | `blend-audio --tight-kick --hp "AirPods Max 2"` |
| Universal Combined Bass | `blend-audio --tight-kick --universal --bass-profile combined` |
| Universal Combined Bass Tactile | `blend-audio --tight-kick --universal --bass-profile tactile` |
| Original AirPods Max with Tight Kick and Galaxy S26+ Vocals | `blend-audio --tight-kick --galaxy-s26-plus` |
| Atmos Binaural Tight Kick with Galaxy S26+ Vocals for other headphones | `blend-audio --tight-kick --universal --binaural` |
| Atmos Binaural Tight Kick tuned for a measured headphone | `blend-audio --tight-kick --binaural --hp "Sennheiser HD 600"` |
| Uncalibrated stereo headphones, IEMs, or unfamiliar output | `blend-audio --tight-kick --universal` |
| Universal Tight Kick with a final limiter | `blend-audio --tight-kick --universal --limiter` |
| Laptop speakers | `blend-audio --tight-kick --speakers laptop` |
| Full-range desktop speakers | `blend-audio --tight-kick --speakers desktop` |
| A measured headphone, such as Sennheiser HD600 | `blend-audio --tight-kick --hp hd600` |
| SteelSeries Arctis Nova Pro Wireless | `blend-audio --tight-kick --hp "Arctis Nova Pro Wireless"` |
| Arctis Nova Pro Wireless with the bundled Bass voicing | `blend-audio --tight-kick --hp "Arctis Nova Pro Wireless" --eq "Arctis Nova Pro Wireless Bass.txt"` |
| A local AutoEQ, Equalizer APO, or REW correction | `blend-audio --tight-kick --eq my-headphones.txt` |
| Stereo music with virtual room and surround cues | `blend-audio --surround` |
| Stereo Atmos-style tuning based on R32 measurements | `blend-audio --atmos` |
| An existing binaural mix with independent ear channels | `blend-audio --binaural` |

The AirPods Max 2 preset uses the project's saved AirPods Max calibration and S26+ vocal EQ. Add `--limiter` to the Max 2 command to generate a separate peak-limited preset. [Import the AirPods Max 2 preset](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2).json>)

### Combined Bass for AirPods Max 2

**Combined Bass** consolidates the cumulative Thick Bass tuning into one standalone preset. It carries the bass changes developed through the Hard Kick, Solid Bass and Bass Impact listening sessions, together with the Galaxy vocal EQ.

| Contribution | What it adds |
| --- | --- |
| Hard Kick | Smoother bass corrections with less lingering filter energy after the drum hit. |
| Solid Bass | A deeper thump around 55–80 Hz with the upper-bass shoulder controlled. |
| Bass Impact | More weight and punch through the 55–100 Hz region. |
| Thick Bass | Body around 100–160 Hz and a small cut near 245 Hz to control warmth. |
| Playback gain and peak control | The latest listening gain adjustment and a stereo-linked, 4× oversampled peak limiter. |

Import the [Combined Bass JSON](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass).json>) into EasyEffects **Output → Presets**, then select it. The Arch package includes it in Community Presets.

The EQ uses the shared AirPods Max calibration. The gain was adjusted against unprocessed PipeWire playback on the development setup. Loudness matching was measured on particular passages, and the difference varies with the track and output setup. Strong bass peaks can engage the limiter and reduce the loudest hits.

To install the exact Combined Bass settings from a clone into native EasyEffects:

```bash
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/easyeffects/output"
cp "presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass).json" \
    "${XDG_DATA_HOME:-$HOME/.local/share}/easyeffects/output/"
easyeffects -l "Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass)"
```

For Flatpak, import the JSON in the app or copy it into `~/.var/app/com.github.wwmm.easyeffects/data/easyeffects/output/`. Select a device association in EasyEffects to load it when the headphones reconnect. The `blend-audio --tight-kick --hp "AirPods Max 2"` command generates the base preset. Add `--bass-profile combined` or `--bass-profile tactile` to export the corresponding saved listening profile.

### Combined Bass Tactile

This variation builds on Combined Bass with three broad EQ adjustments applied equally to the mid and side channels. A 1.1 dB bell at 105 Hz adds a little more kick impact, a 0.55 dB cut at 270 Hz eases low-mid thickness, and a 0.55 dB lift at 3.3 kHz emphasizes attack detail. Listen to plucked bass, snare hits and percussion. Vocal consonants can sound slightly crisper too.

It uses Combined Bass's playback gain and stereo-linked peak limiter. Import the [Tactile JSON](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass Tactile).json>) in EasyEffects, or install it from a clone:

```bash
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/easyeffects/output"
cp "presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass Tactile).json" \
    "${XDG_DATA_HOME:-$HOME/.local/share}/easyeffects/output/"
easyeffects -l "Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max 2, Combined Bass Tactile)"
```

**Atmos Binaural Tight Kick (Universal)** carries the Atmos Binaural tuning over to other stereo headphones and IEMs. During generation, Blend removes the measured AirPods correction from the saved reference, then applies Tight Kick alignment and the S26+ vocal EQ. The standalone preset uses EQ and a level meter. [Import the Universal Atmos Binaural preset](<presets/Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (Universal).json>)

The original AirPods Max command writes **Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (AirPods Max)**. Running `--tight-kick` alone selects the earlier **Galaxy Mids Voice Focus Plus** variant. All spatial modes take stereo PCM input. Any Dolby Atmos object decoding or head tracking happens upstream.

Universal Tight Kick uses only EQ and a level meter by default. Use `--limiter` to generate a separate preset with a final limiter, or `--no-limiter` to regenerate the earlier **(Universal, No Limiter)** preset by name.

Run `blend-audio --help` for the full CLI. The Universal, AirPods and speaker Tight Kick presets work offline with the bundled data. Measured headphone and room modes fetch the ASH file index and relevant filters on first use, then cache them under `$XDG_CACHE_HOME/ashbuild` or `~/.cache/ashbuild`.

### Universal Combined Bass and Tactile

These versions carry the Combined Bass and Tactile controls to uncalibrated stereo headphones and IEMs. They use an additional shared EQ stage to remove the bundled AirPods correction, with its overall level referenced to 500–2000 Hz. The correction is limited to ±6 dB and tapered at the measurement's bandwidth edges. The same correction reaches both ears, preserving the center-versus-side vocal balance.

Generate either profile offline from the clone:

```bash
blend-audio --tight-kick --universal --bass-profile combined
blend-audio --tight-kick --universal --bass-profile tactile
```

Select **Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (Universal, Combined Bass Tactile)** in EasyEffects, or load it from a terminal:

```bash
easyeffects -l "Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals (Universal, Combined Bass Tactile)"
```

Both profiles include the peak limiter and are available as standalone JSON imports and Arch Community Presets. `--compute cuda` uses CUDA for the Universal correction's offline filter design. `--level -2` lowers the saved listening level by 2 dB. The profiles use the saved 48 kHz design and native EQ during playback. Their bass impact and perceived loudness depend on the recording, headphone response and fit.

### How headphone tuning works

Use `--hp` with a model name to apply a stored headphone measurement. For an unlisted model, `blend-audio --tight-kick --hp "My Headphones" --eq my-headphones.txt` uses your local correction. Omit `--eq` to generate an uncalibrated preset labeled with that model. Use `blend-audio --find-hp "Arctis"` to see available ASH matches. The Arctis Nova Pro Wireless profile combines the wired Nova Pro measurement with the bundled wireless correction. To select the Bass voicing from outside the clone after installing the Arch package, pass `--eq "/usr/share/blend-audio/Arctis Nova Pro Wireless Bass.txt"`.

Blend measures the generated EQ’s strongest bass peak from 20–140 Hz against its median level from 400–1500 Hz. At the design rate, it adds a 125 Hz shelving cut to both channels only when the bass exceeds the target. At default settings, the target is 5 dB above the mids for ordinary headphone playback and 3 dB for Voice. The bundled Arctis Bass voicing adds 2 dB to that allowance, giving its Tight Kick preset a 7 dB target. Headphone fit, ear-pad seal and the driver's bass extension still determine how much bass reaches your ears.

Blend checks EQ headroom at 44.1, 48, 88.2, 96, 176.4 and 192 kHz. Measured SteelSeries Arctis Nova models start at −7 dB input and use extra EQ output attenuation when needed. Other headphone presets choose their input trim from the fitted response. Headphone presets use the calibrated EQ for bass. Game and Voice retain their dedicated dynamics. Presets with a limiter reserve 1 dB at its output for intersample peaks. `--level` adjusts the calibrated level in dB, and positive values use some of the available headroom.

## Other Linux distributions and Flatpak

Use a PipeWire session with WirePlumber and EasyEffects 8.2.9 or newer for the Mid-Side Equalizer. For native EasyEffects, install your distribution's LSP LV2 and Calf LV2 packages. Tight Kick uses LSP effects. Some other Blend presets also use Calf. To build from source, install Swift 6.3 or newer, GNU Make, pkg-config and the GTK4, libadwaita 1.5 or newer, and GtkSourceView 5 development packages. On Debian-family systems the corresponding development packages include `libgtk-4-dev`, `libadwaita-1-dev` and `libgtksourceview-5-dev`. Measured designs use Git and curl for first-time downloads. Run `make build` and launch `.build/release/blend-gui` or `.build/release/blend-audio`.

Alternatively, install EasyEffects from Flathub and launch it once. From the clone, generate the preset into its data directory and select it in the app. [EasyEffects on Flathub](https://flathub.org/apps/com.github.wwmm.easyeffects)

```bash
flatpak install flathub com.github.wwmm.easyeffects
flatpak run com.github.wwmm.easyeffects
```

```bash
blend-audio --tight-kick --universal \
    --ee-dir "$HOME/.var/app/com.github.wwmm.easyeffects/data/easyeffects"
```

Blend detects existing Flatpak data first. If you also use native EasyEffects, target it explicitly with `--ee-dir "${XDG_DATA_HOME:-$HOME/.local/share}/easyeffects"`. To generate files without installing them, pass `--out ./presets`. Import the file from `output/` into EasyEffects. You can copy that JSON alone to another machine with the required plugins.

## CUDA and processing rate

On supported NVIDIA hardware, Swift loads the CUDA runtime and cuFFT for offline filter design. Install a compatible NVIDIA driver and CUDA toolkit to request GPU generation. Playback runs in EasyEffects. The default backend is `auto`; choose `cpu` or `cuda` to request a specific backend.

```bash
blend-audio --tight-kick --galaxy-s26-plus --compute cuda
```

Tight Kick fits its EQ at 48 kHz by default. Use `--ir-rate 96000` to optimize the native bands for a 96 kHz graph. The preset plays directly at the graph rate without resampling an external impulse.

## Live spectrogram

Run `blend-audio spectrogram` to view the signal going to the output device. Add `--pre` to inspect the audio entering EasyEffects or `--source NAME.monitor` to select an explicit monitor. The Swift analyzer shows the louder channel in each logarithmic frequency band. The live display uses FFplay and the capture uses `parec` and `pactl`. On Arch, install `ffmpeg` and `libpulse` for this feature.

## Tests and licenses

Run `make test` from a checkout. The tests check the saved bass settings, calibration and headroom, CPU and optional CUDA filter design, spatial routing, spectrogram analysis and preset installation. Tests write to temporary directories.

Blend's Swift code and tests use **GNU GPL version 3 only**. The bundled acoustic data have separate terms, including CC BY-NC-SA 4.0 for the voicing curves and Tight Kick reference impulse. [GPLv3](LICENSE) · [Audio data licenses and attribution](THIRD_PARTY.md)

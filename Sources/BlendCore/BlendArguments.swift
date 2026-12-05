// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum BlendArguments {
  static let flags: Set<String> = [
    "universal", "iem", "over-ear", "laptop-sharp", "no-room", "binaural", "binaural-bass",
    "tight-kick",
    "limiter", "no-limiter", "clear-mids", "samsung-mids", "galaxy-s26-plus", "original-mids",
    "no-align", "fit", "all", "leveler", "louder", "list-rooms",
  ]
  static let parameters: Set<String> = [
    "hp", "eq", "speakers", "bass-profile", "compute", "ir-rate", "room", "head", "angle", "mix",
    "bass", "treble",
    "vocals", "smooth", "space", "width", "direct-bass", "height", "ear", "modes", "levels",
    "level", "name",
    "ee-dir", "out", "find-hp",
  ]

  public static func parse(_ tokens: [String]) throws -> GenerationOptions {
    var values: [String: String] = [:]
    var switches: Set<String> = []
    var index = 0
    while index < tokens.count {
      let token = tokens[index]
      index += 1
      guard token.hasPrefix("--") else {
        throw BlendError("Unexpected argument '\(token)'. Use --help for options.")
      }
      let fields = token.dropFirst(2).split(
        separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      let key = fields.first.map(String.init) ?? ""
      let inline = fields.count > 1 ? String(fields[1]) : nil
      if flags.contains(key) {
        guard inline == nil else { throw BlendError("--\(key) does not take a value.") }
        switches.insert(key)
      } else if parameters.contains(key) || ["atmos", "surround"].contains(key) {
        if let inline {
          values[key] = inline
        } else if index < tokens.count && !tokens[index].hasPrefix("--") {
          values[key] = tokens[index]
          index += 1
        } else if key == "atmos" || key == "surround" {
          values[key] = key == "atmos" ? "0.75" : "0.65"
        } else {
          throw BlendError("--\(key) needs a value.")
        }
      } else {
        throw BlendError("Unknown option --\(key). Use --help for available options.")
      }
    }
    if values["hp"] != nil && switches.contains("universal") {
      throw BlendError("Choose one of --hp and --universal.")
    }
    if switches.contains("limiter") && switches.contains("no-limiter") {
      throw BlendError("Choose one limiter setting.")
    }
    if let angle = values["angle"], Int(angle) == nil {
      throw BlendError("--angle needs an integer.")
    }
    if let name = values["name"] { try BlendLibrary.checkedName(name) }
    for option in ["hp", "name", "eq", "ee-dir", "out"]
    where values[option]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
      throw BlendError("--\(option) needs a nonempty value.")
    }
    return GenerationOptions(values: values, flags: switches)
  }

  public static func listRooms() throws -> [String] { try ASH.roomList() }
  public static func findHeadphones(_ query: String) throws -> [String] {
    try ASH.headphoneList(query)
  }

  public static let help = """
    Blend · EasyEffects preset designer

    blend-gui                              Open the Adwaita desktop app
    blend-audio [options]                  Build and install output presets
    blend-audio list                       List the bundled profiles by name
    blend-audio install NAME [--out DIR]   Install a bundled preset, or a JSON file
    blend-audio apply NAME                 Install it and load it in EasyEffects
    blend-audio spectrogram [--help]       Show the live output spectrum

    Tight Kick
      --tight-kick                         Design a Tight Kick preset
      --universal | --hp MODEL             Uncalibrated output or measured headphone
      --speakers laptop|desktop            Target a pair of speakers
      --laptop-sharp                       Sharp tuning for --speakers laptop
      --bass-profile combined|tactile      Saved AirPods Max 2 or Universal bass tuning
      --galaxy-s26-plus | --samsung-mids | --clear-mids | --original-mids
      --compute auto|cpu|cuda              Offline design backend
      --ir-rate HZ                         44100, 48000, 88200, 96000, 176400, 192000
      --limiter | --no-limiter             Peak limiter for AirPods Max 2 or Universal

    Measurement and spatial design
      --eq FILE                            Shared APO, REW or AutoEq correction
      --iem | --over-ear                   Override in-ear compatibility detection
      --surround [0..1] | --atmos [0..1]   Measured surround or Atmos-style layout
      --binaural | --binaural-bass | --no-room
      --room ID --head ID --angle DEG      Room, measurement head and front angle
      --ear FACTOR --fit                   Ear size or small/large comparison
      --space AMOUNT --width FACTOR --height AMOUNT --direct-bass HZ --no-align
      --mix NAME=WEIGHT,...                apple, atmos, sonic, gsx, kef, dts, sbx, waves
      --bass DB --treble DB --vocals DB --smooth DB
      --modes LIST                         music,movie,game,voice,stereo,room or all
      --levels LIST                        fidelity,loud,balanced,clean or all
      --all                                All modes and levels
      --list-rooms | --find-hp WORDS       Browse the cached ASH measurement index

    Output
      --level DB | --louder                Adjust playback gain (--louder adds 1.5 dB)
      --leveler                            Add automatic loudness control
      --name LABEL                         Override the generated preset label
      --out DIR | --ee-dir DIR             Write under DIR/output (Flatpak/native auto-detected)

    Examples
      blend-audio --tight-kick --hp "AirPods Max 2" --bass-profile tactile
      blend-audio --tight-kick --universal --bass-profile combined
      blend-audio --speakers laptop --laptop-sharp
    """
}

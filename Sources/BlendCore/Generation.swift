// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct GenerationOptions: Sendable {
  public var values: [String: String]
  public var flags: Set<String>

  public init(values: [String: String] = [:], flags: Set<String> = []) {
    self.values = values
    self.flags = flags
  }

  subscript(_ key: String) -> String? { values[key] }
  func has(_ key: String) -> Bool { flags.contains(key) || values[key] != nil }
  func number(_ key: String, _ fallback: Double) -> Double {
    values[key].flatMap(Double.init) ?? fallback
  }
  // A saved CLI invocation may spell out the defaults shared by all modes.
  // Preserve that invocation when a mode fixes a control to its default value.
  func differsFromDefault(_ key: String) -> Bool {
    guard let value = values[key] else { return flags.contains(key) }
    switch key {
    case "compute": return value != "auto"
    case "head": return value != "C1"
    case "modes": return value != "music"
    case "angle": return Int(value) != 30
    case "ir-rate": return Int(value) != 48000
    case "bass": return Double(value) != 11
    case "treble", "level": return Double(value) != 0
    case "vocals", "width", "ear": return Double(value) != 1
    default: return true
    }
  }
  func allow(_ allowed: Set<String>, for mode: String) throws {
    if let key = Set(values.keys).union(flags).subtracting(allowed).sorted().first(
      where: differsFromDefault)
    {
      throw DesignError("--\(key) does not apply to \(mode).")
    }
  }
}

struct DesignError: LocalizedError {
  let errorDescription: String?
  init(_ text: String) { errorDescription = text }
}

typealias Settings = [String: Any]
typealias Plugins = [(String, Settings)]
typealias Matrix = [[Double]]
typealias Rendered = (name: String, data: Data)
typealias DSP = BlendDSP

let applePath = "HpCFs/FIRs_Stereo/Apple/HpCF_Apple_AirPods_Max__Average.wav"
func flat(_ v: Double = 0) -> [Double] { [Double](repeating: v, count: DSP.frequencies.count) }
func db(_ type: String, _ hz: Double, _ gain: Double = 0, _ q: Double = 0.7071) -> [Double] {
  DSP.biquadDB(type, frequency: hz, gain: gain, q: q)
}
func add(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map(+) }
func subtract(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map(-) }
func times(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map(*) }
func scale(_ a: [Double], _ s: Double) -> [Double] { a.map { $0 * s } }
func clamp(_ x: Double, _ a: Double, _ b: Double) -> Double { min(max(x, a), b) }
func meanBand(_ values: [Double], _ lo: Double, _ hi: Double) -> Double {
  let f = DSP.frequencies
  let a = Int(ceil(lo / f[1]))
  let b = min(Int(hi / f[1]), values.count - 1)
  return values[a...b].reduce(0, +) / Double(b - a + 1)
}
func diagonal(_ l: [Double], _ r: [Double]) -> Matrix {
  let n = max(l.count, r.count)
  let zero = Array(repeating: 0.0, count: n)
  return [padded(l, n), zero, zero, padded(r, n)]
}
func padded(_ a: [Double], _ n: Int) -> [Double] {
  a.count < n ? a + Array(repeating: 0, count: n - a.count) : Array(a.prefix(n))
}
func blockData(_ url: URL) throws -> Settings {
  guard let dict = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Settings else {
    throw DesignError("Invalid preset data in \(url.lastPathComponent).")
  }
  return dict
}
func encoded(_ name: String, _ plugins: Plugins) throws -> Rendered {
  var output: Settings = ["blocklist": [String](), "plugins_order": plugins.map(\.0)]
  for (key, settings) in plugins { output[key] = settings }
  let data = try JSONSerialization.data(
    withJSONObject: ["output": output], options: [.prettyPrinted, .sortedKeys])
  return (name, data)
}
func unpack(_ url: URL) throws -> Plugins {
  guard let output = try blockData(url)["output"] as? Settings,
    let order = output["plugins_order"] as? [String]
  else {
    throw DesignError("Invalid EasyEffects preset in \(url.lastPathComponent).")
  }
  return try order.map { key in
    guard let settings = output[key] as? Settings else {
      throw DesignError("Missing processor \(key).")
    }
    return (key, settings)
  }
}
func setGain(_ plugins: inout Plugins, _ gain: Double) throws {
  guard gain.isFinite, (-36...36).contains(gain) else {
    throw DesignError(
      "EQ input gain \(gain) dB exceeds the EasyEffects range. Reduce the boost or --level.")
  }
  guard let index = plugins.firstIndex(where: { isEQ($0.0) }) else {
    throw DesignError("Preset has no playback EQ.")
  }
  plugins[index].1["input-gain"] = gain
}
func isEQ(_ name: String) -> Bool {
  name.hasPrefix("equalizer#") || name.hasPrefix("midside_equalizer#")
}
func fileURL(_ path: String) -> URL {
  URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
}

public enum BlendGenerator {
  public static func generate(_ options: GenerationOptions, resources: URL) throws -> [(
    name: String, data: Data
  )] {
    let design = try PresetDesign(options, root: resources)
    if options.has("tight-kick") { return [try design.kick()] }
    if options.has("laptop-sharp") { return [try design.laptopSharp()] }
    return try design.regular()
  }
}

struct PresetDesign {
  let o: GenerationOptions
  let root: URL
  let processors: [String: Settings]
  let push: Double
  var compute: String { o["compute"] ?? "auto" }
  let allModes = ["music", "movie", "game", "voice", "stereo", "room"]
  let allLevels = ["fidelity", "loud", "balanced", "clean"]
  var binaural: Bool { o.has("binaural") }
  var isAtmos: Bool { o.has("atmos") }
  var speaker: String? { o["speakers"] }
  var space: Double { o.number("space", isAtmos ? 0 : 1) }
  var isUniversal: Bool {
    o.has("universal") || o["hp"]?.lowercased() == "none"
      || (o["eq"] != nil && o["hp"] == nil && speaker == nil)
  }
  var deviceName: String? { o.has("universal") ? "none" : o["hp"] }
  var eqURL: URL? { o["eq"].map(fileURL) }
  var rate: Int { Int(o["ir-rate"] ?? "48000") ?? 48000 }

  init(_ options: GenerationOptions, root: URL) throws {
    o = options
    self.root = root
    push = o.number("level", 0) + (o.has("louder") ? 1.5 : 0)
    guard
      let bank = try blockData(root.appendingPathComponent("data/processors.json"))
        as? [String: Settings]
    else { throw DesignError("Invalid EasyEffects processor templates.") }
    processors = bank
    try validate()
  }

  func validate() throws {
    let numeric = [
      "angle", "bass", "treble", "vocals", "smooth", "space", "width", "direct-bass", "height",
      "ear", "surround", "atmos", "level", "ir-rate",
    ]
    for k in numeric where o[k] != nil {
      guard let v = Double(o[k]!), v.isFinite else {
        throw DesignError("--\(k) needs a finite number.")
      }
    }
    if let name = o["name"],
      name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains("\0")
    {
      throw DesignError("Use a preset name without path separators.")
    }
    if let target = speaker, !["desktop", "laptop"].contains(target) {
      throw DesignError("--speakers accepts desktop or laptop.")
    }
    guard o.number("width", 1) >= 0, space >= 0, o.number("ear", 1) > 0,
      (0..<24000).contains(o.number("direct-bass", 100))
    else { throw DesignError("Invalid width, ear size, space or direct-bass crossover.") }
    for k in ["atmos", "surround"] where o.has(k) {
      guard speaker == nil, (0...1).contains(o.number(k, 0.65)) else {
        throw DesignError("--\(k) needs headphones and a strength between 0 and 1.")
      }
    }
    if isAtmos && o.has("surround") { throw DesignError("Choose Atmos or Surround.") }
    if o.has("no-room") || o.has("binaural-bass") {
      if speaker != nil || isAtmos || o.has("surround") || binaural
        || (o.has("no-room") && o.has("binaural-bass"))
      {
        throw DesignError("Choose a single headphone signal path.")
      }
    }
    let common: Set<String> = ["name", "out", "ee-dir", "level", "louder"]
    if o.has("laptop-sharp") {
      guard speaker == "laptop" else {
        throw DesignError("--laptop-sharp requires --speakers laptop.")
      }
      try o.allow(common.union(["speakers", "laptop-sharp"]), for: "Laptop Speakers Sharp")
    }
    let mids = ["clear-mids", "samsung-mids", "original-mids", "galaxy-s26-plus"]
    if mids.filter({ o.has($0) }).count > 1 {
      throw DesignError("Choose one Tight Kick vocal tuning.")
    }
    let kickKeys: Set<String> = [
      "tight-kick", "hp", "speakers", "eq", "universal", "compute", "ir-rate", "limiter",
      "no-limiter", "binaural", "bass-profile",
    ]
    if o.has("tight-kick") {
      try o.allow(common.union(kickKeys).union(mids), for: "Tight Kick")
      guard ["auto", "cpu", "cuda"].contains(compute),
        let sampleRate = Int(o["ir-rate"] ?? "48000"),
        [44100, 48000, 88200, 96000, 176400, 192000].contains(sampleRate)
      else { throw DesignError("Invalid Tight Kick compute backend or graph rate.") }
      if speaker != nil && (deviceName != nil || binaural) || o.has("universal") && o.has("hp") {
        throw DesignError("Choose a single Tight Kick output.")
      }
      if let hp = deviceName, hp.trimmingCharacters(in: .whitespaces).isEmpty {
        throw DesignError("Provide a headphone name or none.")
      }
      if o.has("no-limiter") && o.has("limiter") {
        throw DesignError("Choose one limiter setting.")
      }
      if o.has("bass-profile") {
        guard ["combined", "tactile"].contains(o["bass-profile"]) else {
          throw DesignError("Unknown saved bass profile.")
        }
        try o.allow(
          common.union([
            "tight-kick", "hp", "universal", "compute", "bass-profile", "galaxy-s26-plus",
          ]), for: "a saved bass profile")
      }
    } else {
      for k in Set(mids).union([
        "universal", "compute", "ir-rate", "limiter", "no-limiter", "bass-profile",
      ]) where o.differsFromDefault(k) {
        throw DesignError("--\(k) requires --tight-kick.")
      }
      if binaural && !isAtmos {
        try o.allow(common.union(["binaural", "hp", "eq"]), for: "a pre-rendered binaural input")
      }
    }
  }

  func list(_ key: String, choices: [String], fallback: [String]) throws -> [String] {
    guard let raw = o[key] else { return o.has("all") ? choices : fallback }
    if raw == "all" || o.has("all") { return choices }
    let words = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    guard !words.isEmpty, words.allSatisfy(choices.contains) else {
      throw DesignError("--\(key) accepts \(choices.joined(separator:", ")).")
    }
    return words
  }

  func processor(_ key: String) throws -> (String, Settings) {
    guard let s = processors[key] else { throw DesignError("Missing processor template \(key).") }
    return (key, s)
  }

  func profile(_ query: String) throws -> (model: String, path: String?, factory: String?) {
    try ASH.headphone(query, customEQ: eqURL != nil, eqURL: eqURL, resources: root)
  }

  func measurement(_ path: String) throws -> (rate: Int, channels: [[Double]]) {
    if path == applePath {
      return try DSP.readWAV(
        root.appendingPathComponent("data/\((path as NSString).lastPathComponent)"))
    }
    return try ASH.measurement(path)
  }

  func deviceCurves(_ path: String?) throws -> Matrix {
    guard let path else { return [flat(), flat()] }
    let h = try measurement(path)
    guard !h.channels.isEmpty else { throw DesignError("Empty measurement \(path).") }
    return (0..<2).map {
      DSP.tame(DSP.magnitudeDB(h.channels[$0 % h.channels.count], rate: h.rate))
    }
  }

  func harman() throws -> [Double] {
    let h = try measurement(
      "Additional_Filters/FIRs_Stereo/Diffuse-Field_Target_to_Harman_Target.wav")
    let hdb = DSP.magnitudeDB(h.channels[0], rate: h.rate)
    let offset = meanBand(hdb, 500, 2000)
    return hdb.map { $0 - offset }
  }

  func tone(atmos: Bool) throws -> [Double] {
    let standard =
      atmos
      ? "atmos=.35,apple=.2,sonic=.15,kef=.12,gsx=.1,dts=.08"
      : "apple=.3,atmos=.2,sonic=.2,gsx=.1,kef=.12,dts=.08"
    let mix = o["mix"] ?? standard
    let curves = try JSONDecoder().decode(
      [String: [Double]].self,
      from: Data(contentsOf: root.appendingPathComponent("data/voicings.json")))
    var weights = [String: Double]()
    for token in mix.replacingOccurrences(of: " ", with: "").split(separator: ",")
    where token != "none" {
      let parts = token.split(separator: "=", maxSplits: 1)
      guard let first = parts.first, let weight = Double(parts.count == 2 ? String(parts[1]) : "1"),
        weight.isFinite, curves[String(first)] != nil
      else { throw DesignError("Invalid voicing weight \(token).") }
      weights[String(first)] = weight
    }
    let grid = (0..<60).map { log(20.0) + Double($0) / 6 * log(2.0) }
    let f = DSP.frequencies.map { log(max(1, $0)) }
    var v = flat()
    for name in weights.keys.sorted() {
      guard let values = curves[name], values.count == grid.count, let w = weights[name] else {
        throw DesignError("Invalid voicing \(name).")
      }
      var t = DSP.interpolate(grid, values, at: f)
      if name == "gsx" {
        t = times(t, DSP.logWindow(4500 / 1.26, 4500, 11000, 11000 * 1.26).map { 1 - $0 })
      }
      v = add(v, scale(t, w))
    }
    v = v.map { clamp($0, -3, 3) }
    return add(v, times(DSP.logWindow(1000, 1500, 5000, 7000), v.map { max(0, -1 - $0) }))
  }

  func bass(_ amount: Double) -> [Double] {
    add(add(db("LS", 105, clamp(amount, -6, 6)), db("LS", 65, max(amount - 6, 0))), db("HP", 18))
  }

  func punch(_ mode: String) -> [Double] {
    guard mode != "voice" else { return flat() }
    return add(
      add(db("PK", 75, 3, 1.1), db("PK", 220, -1.5, 1.2)),
      add(db("PK", 4000, 3, 1.2), db("HS", 6500, 2.5, 0.7)))
  }

  func calibrate(
    _ plugins: inout Plugins, model: String, mode: String, rate: Int = 48000, offset: Double = 0,
    maxInput: Double = 0
  ) throws {
    plugins.removeAll { $0.0 == "loudness#0" && ($0.1["volume"] as? Double ?? 0) == 0 }
    if let i = plugins.firstIndex(where: { $0.0 == "multiband_compressor#1" }) {
      plugins[i].1["bypass"] = true
      if var band = plugins[i].1["band0"] as? Settings {
        band["makeup"] = min(0, band["makeup"] as? Double ?? 0)
        plugins[i].1["band0"] = band
      }
    }
    let extraBass = try ASH.isArctisBass(eqURL, resources: root)
    let target = mode == "voice" ? 3.0 : (extraBass ? 7.0 : 5.0)
    _ = try DSP.shapeHeadphoneBass(&plugins, rate: rate, target: target)
    let limiter = plugins.firstIndex {
      $0.0.hasPrefix("limiter#") && ($0.1["bypass"] as? Bool != true)
    }
    var ceiling = -1.0
    if let i = limiter {
      ceiling = (plugins[i].1["threshold"] as? Double ?? -1) - 2
      plugins[i].1["output-gain"] = min(-1, plugins[i].1["output-gain"] as? Double ?? 0)
    }
    let rates = [44100, 48000, 88200, 96000, 176400, 192000]
    var bound = 0.0
    for r in rates {
      bound = max(bound, try DSP.headroom(plugins, rate: r, transients: limiter == nil))
    }
    let safe =
      min(0, maxInput, floor(10 * (ceiling - 20 * log10(max(1e-12, bound)))) / 10) + offset
    let gain =
      model.range(
        of: #"^SteelSeries Arctis Nova(?: [^,]+)?$"#,
        options: [.regularExpression, .caseInsensitive]) == nil ? max(safe, -36) : -7
    guard let i = plugins.firstIndex(where: { isEQ($0.0) }) else {
      throw DesignError("Missing playback EQ.")
    }
    let out =
      (((plugins[i].1["output-gain"] as? Double ?? 0) + min(0, safe - gain)) * 100).rounded()
      / 100
    guard (-36...36).contains(out) else {
      throw DesignError("Device correction exceeds the EasyEffects output gain range.")
    }
    plugins[i].1["output-gain"] = out
    try setGain(&plugins, ((gain + push) * 100).rounded() / 100)

  }
}

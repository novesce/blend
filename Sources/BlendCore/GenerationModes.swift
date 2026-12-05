// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct ListeningMode {
  let name: String, tone: Double, bass: Double, vocals: Double, space: Double, width: Double
  let dynamics: String, leveler: Bool, align: Bool
  init(_ name: String) {
    self.name = name
    switch name {
    case "movie":
      (tone, bass, vocals, space, width, dynamics, leveler, align) = (
        1, 0, 1.5, 1.15, 1, "gentle", false, true
      )
    case "game":
      (tone, bass, vocals, space, width, dynamics, leveler, align) = (
        0.5, -3, -1.5, 0.6, 1, "game", false, false
      )
    case "voice":
      (tone, bass, vocals, space, width, dynamics, leveler, align) = (
        0.5, -5, 2.5, 0.5, 0.9, "voice", false, false
      )
    case "stereo":
      (tone, bass, vocals, space, width, dynamics, leveler, align) = (
        0, 0, -1.5, 0, 1, "none", true, true
      )
    case "room":
      (tone, bass, vocals, space, width, dynamics, leveler, align) = (
        1, -5, -1.5, 1, 1, "gentle", true, true
      )
    default:
      (tone, bass, vocals, space, width, dynamics, leveler, align) = (
        1, 0, 0, 1, 1, "gentle", true, true
      )
    }
  }
}

extension PresetDesign {
  func laptopSharp() throws -> Rendered {
    var rumble = try processor("filter#0")
    rumble.1["quality"] = 0.7071
    rumble.1["slope"] = "x1"
    var compressor = try processor("compressor#3").1
    compressor.merge([
      "threshold": -30.0, "ratio": 3.0, "knee": -6.0, "attack": 20.0, "release": 250.0,
      "dry": 0.0, "wet": 20 * log10(0.25), "hpf-mode": "Off",
    ]) { _, v in v }
    if var sc = compressor["sidechain"] as? Settings {
      sc["reactivity"] = 20.0
      compressor["sidechain"] = sc
    }
    let body = times(db("PK", 125, 1.65, 1.05), DSP.logWindow(65, 95, 160, 280))
    let response = [
      body, db("PK", 150, 2, 1), db("PK", 400, -3, 1), db("PK", 2500, 2.5, 0.9), db("HS", 6000, 4),
      db("HS", 12000, 3), db("HP", 100),
    ].reduce(flat(), add)
    let h = try DSP.minPhase(response, taps: 8192)
    var filters = try DSP.fitNativeEQ(Timing.align(diagonal(h, h), backend: "cpu", strict: false))
    let trim = try DSP.peakTrim(filters, ceiling: -2)
    try setGain(&filters, min(0, trim) + push)
    var lim = try processor("limiter#0")
    lim.1["input-gain"] = -3.0
    lim.1["release"] = 80.0
    return try encoded(
      o["name"] ?? "Blend Laptop Speakers Sharp Tight Kick",
      [rumble, ("compressor#0", compressor)] + filters + [lim])
  }

  func regular() throws -> [Rendered] {
    let modes = try list("modes", choices: allModes, fallback: ["music"])
    let requestedLevels = try list("levels", choices: allLevels, fallback: [])
    if o.has("no-room") && !requestedLevels.isEmpty && requestedLevels != ["fidelity"] {
      throw DesignError("--no-room builds only Fidelity.")
    }
    if (o.has("surround") || o.has("binaural-bass")) && !requestedLevels.isEmpty
      && !requestedLevels.contains("fidelity")
    {
      throw DesignError("This signal path requires Fidelity.")
    }
    if speaker != nil { return try speakers(modes: modes, levels: requestedLevels) }
    let direct = o.has("no-room") || binaural
    let device = try profile(
      deviceName ?? (binaural && !isAtmos || eqURL != nil ? "none" : "AirPods Max"))
    var dev = try deviceCurves(device.path)
    let extras = [device.factory.map(fileURL), eqURL].compactMap { $0 }
    for file in extras {
      let delta = try ASH.eqCurve(file)
      dev = dev.map { add($0, delta) }
    }
    if binaural && !isAtmos {
      let h = try dev.map { try DSP.minPhase($0) }
      let label =
        o["name"]
        ?? ((deviceName != nil && device.model != "Universal")
          ? device.model : eqURL?.deletingPathExtension().lastPathComponent ?? "")
      let name = "Blend Binaural" + (label.isEmpty ? "" : " (\(label))")
      return [
        try fidelity(
          name, kernel: diagonal(h[0], h[1]), device: device.model, mode: "music", spatial: false)
      ]
    }
    var label = "no correction"
    if device.model != "Universal" {
      label =
        (device.path != nil && device.path != applePath)
        ? device.model.split(separator: " ", maxSplits: 1).last.map(String.init) ?? device.model
        : device.model
    } else if let url = eqURL {
      label = url.deletingPathExtension().lastPathComponent.replacingOccurrences(
        of: #"(?i)[\s_-]*(parametric|graphic)?[\s_-]*eq$"#, with: "", options: .regularExpression
      ).trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
      if label.isEmpty { label = "custom EQ" }
    }
    let iemPattern =
      #"airpods(?!.*max)|buds|earpods|earbud|in-ear|\biem|true.?wireless|\btws\b|wf-|\bie[_ ]?\d|\ber\d|\bse\d{3}|fit.pro|powerbeats|urbeats|ibeats|beats.flex|ear.\(\d\)|^(kz|cca|trn|truthear|7hz|tin.hifi|blon|tanchjim|kiwi.ears|simgot|letshuoer|tangzu|thieaudio|dunu|campfire|64.audio|etymotic|tripowin|qdc|softears|empire.ears|unique.melody)\b"#
    if !direct && !o.has("over-ear")
      && (o.has("iem")
        || label.range(of: iemPattern, options: [.regularExpression, .caseInsensitive]) != nil)
    {
      let h = try measurement(
        "Compatibility_Filters/FIRs_Stereo/Compatibility_In-Ear_Headphones.wav")
      dev = (0..<2).map {
        add(dev[$0], DSP.magnitudeDB(h.channels[$0 % h.channels.count], rate: h.rate))
      }
    }
    label = o["name"] ?? label
    let target = try harman()
    let voicing = try tone(atmos: isAtmos)
    let room = try direct ? nil : directions().fit(o.number("ear", 1))
    let reference =
      try modes.contains(where: {
        levels(for: $0, chosen: requestedLevels).contains(where: { $0 != "fidelity" })
      }) ? levelReference(dev) : nil
    var results = [Rendered]()
    var musicReference: Matrix?
    let fits: [(String, Double)] =
      o.has("fit") && room != nil
      ? [("", 1), ("Fit Small Ears", 0.92), ("Fit Large Ears", 1.08)] : [("", 1)]
    for (tag, ear) in fits {
      let measured = try room?.fit(ear)
      for m in (tag.isEmpty ? modes : ["music"]) {
        let mode = ListeningMode(m)
        var k = try kernel(
          mode: mode, measured: measured, tone: voicing, target: target, device: dev)
        if tag.isEmpty && m == "music" { musicReference = k }
        if !tag.isEmpty {
          if musicReference == nil {
            musicReference = try kernel(
              mode: mode, measured: room, tone: voicing, target: target, device: dev)
          }
          if let ref = musicReference { k = try holdTimbre(k, ref) }
        }
        var words = ["Blend"]
        if isAtmos { words.append("Atmos") }
        if binaural { words.append("Binaural") }
        words += measured?.tags ?? []
        if !tag.isEmpty { words.append(tag) }
        let generated = try variants(
          k, mode: mode, levels: levels(for: m, chosen: requestedLevels), words: words,
          label: label, model: device.model, reference: reference, device: dev, rear: measured?.rear
        )
        results += generated
      }
    }
    return results
  }

  func kernel(
    mode: ListeningMode, measured: RoomMeasurements?, tone: [Double], target: [Double],
    device: Matrix
  ) throws -> Matrix {
    let amount = o.number("bass", 11) + mode.bass
    let smooth = o.number("smooth", isAtmos ? 0 : 1)
    let vocals = o.number("vocals", 1) + mode.vocals
    var common = [
      scale(tone, mode.tone), bass(amount), db("HS", 6000, o.number("treble", 0)),
      db("PK", 3500, -smooth, 0.7), db("HS", 9000, -smooth),
    ].reduce(flat(), add)
    if mode.name == "game" { common = add(common, db("PK", 2800, 2, 1)) }
    if measured == nil {
      let body = db("LS", 105, binaural ? 2.5 : clamp(amount, -6, 6))
      common = add(subtract(add(common, target), body), db("PK", 2500, vocals, 0.9))
      if isAtmos { common = add(common, punch(mode.name)) }
      let h = try device.map { try DSP.minPhase(add(common, $0)) }
      return normalize(diagonal(h[0], h[1]))
    }
    guard let measured else { throw DesignError("Missing room measurements.") }
    let width = o.number("width", 1) * mode.width
    let stereo = mode.name == "stereo"
    let warm = !stereo && mode.name != "room"
    if !warm { common = subtract(common, db("LS", 105, clamp(amount, -6, 6))) }
    var k: Matrix
    if stereo {
      k = [[0.5 * (1 + width)], [0.5 * (1 - width)], [0.5 * (1 - width)], [0.5 * (1 + width)]]
      common = add(common, target)
    } else {
      let style: RoomStyle
      if !warm {
        style = RoomStyle(
          early: 1, middle: 1, late: 1, fade: nil, center: 1, height: 0, warm: false)
      } else if isAtmos {
        style = RoomStyle(
          early: 0.25, middle: 1.15, late: 1.3, fade: (260, 560),
          center: mode.name == "movie" ? 0.6 : 0.65, height: o.number("height", 0.25), warm: true)
      } else {
        style = RoomStyle(
          early: 0.3, middle: 1.4, late: 1.6, fade: (300, 650),
          center: mode.name == "movie" ? 0.6 : 0.75, height: o.number("height", 0.35), warm: true)
      }
      let stage = space * mode.space
      let strength = o.number("atmos", 0.75)
      let cm = (mode.name == "movie" || mode.name == "voice" ? 0.85 : 0.65) * strength
      let front = measured.front
      k = try roomMatrix(
        front, style: style, amount: stage, width: width, vocals: vocals,
        center: warm && isAtmos ? measured.bed["center"] : nil, centerMix: cm)
      let fc = o.number("direct-bass", warm ? (isAtmos ? 110 : 100) : 0)
      if fc > 0 {
        let (mixed, correction) = directBass(k, front: front, hz: fc, width: width)
        k = mixed
        common = add(common, correction)
      } else {
        let delta = subtract(roomPower(front), roomPower(k))
        let ref = meanBand(delta, 400, 1000)
        common = add(
          common,
          zip(DSP.frequencies, delta).map {
            ($0.1 - ref) * clamp(log(400 / max(1, $0.0)) / log(400 / 150.0), 0, 1)
          })
      }
      if isAtmos && warm {
        k = try atmosArray(k, measured.bed, strength, stage)
        common = add(common, punch(mode.name))
      }
    }
    let correction = try device.map { try DSP.minPhase(add(common, $0)) }
    k = k.indices.map { DSP.convolve(k[$0], correction[$0 % 2]) }
    if mode.align && !o.has("no-align") { k = try Timing.align(k, backend: "cpu", strict: false) }
    return normalize(k)
  }

  func roomPower(_ k: Matrix) -> [Double] {
    var power = flat()
    for path in k {
      let h = DSP.spectrum(path, n: DSP.fftSize)
      for i in power.indices { power[i] += h[i].power / Double(k.count) }
    }
    var sums = [0.0]
    for v in power { sums.append(sums.last! + v) }
    let width = pow(2, 1 / 6.0)
    return power.indices.map { i in
      let lo = min(i, Int(ceil(Double(i) / width)))
      let hi = min(power.count, max(i + 1, Int(Double(i) * width) + 1))
      return 10 * log10(max(1e-30, (sums[hi] - sums[lo]) / Double(hi - lo)))
    }
  }

  func levelReference(_ dev: Matrix) throws -> Matrix {
    let wave = try measurement("BRIRs/R01/BRIR_R01_C1_True_Stereo.wav")
    guard wave.channels.count == 4 else {
      throw DesignError("Expected a true-stereo R01 loudness reference.")
    }
    let fir = try dev.map { try DSP.minPhase($0) }
    let m = wave.channels.enumerated().map {
      DSP.convolve(DSP.to48($1, from: wave.rate), fir[$0 % 2])
    }
    let level = bandRMS([add(m[0], m[2])], 500, 2000)
    guard level > 1e-12 else { throw DesignError("Silent R01 loudness reference.") }
    return m.map { scale($0, 1 / level) }
  }

  func levels(for mode: String, chosen: [String]) -> [String] {
    if !chosen.isEmpty { return chosen }
    if o.has("no-room") || o.has("binaural-bass") || o.has("surround") { return ["fidelity"] }
    return isAtmos || mode == "game" || mode == "voice" ? ["loud"] : ["fidelity"]
  }

  func fidelity(
    _ name: String, kernel: Matrix, device: String?, mode: String, spatial: Bool,
    room: Bool = false, strength: Double = 0
  ) throws -> Rendered {
    var plugins = try DSP.fitNativeEQ(kernel, spatial: spatial, room: room, surround: strength)
    if o.has("leveler") { plugins.insert(try processor("autogain#0"), at: 0) }
    plugins += try [processor("limiter#0"), processor("level_meter#0")]
    if let device {
      try calibrate(&plugins, model: device, mode: mode)
    } else {
      let size = DSP.powerOfTwo(max(65536, 2 * kernel[0].count))
      let paths = kernel.map { DSP.spectrum($0, n: size) }
      var peak = 0.0
      for ear in 0..<2 {
        for j in 0...size / 2 {
          peak = max(peak, paths[ear][j].magnitude + paths[ear + 2][j].magnitude)
        }
      }
      let referenceGain = floor(10 * (-1 - max(0, 20 * log10(max(peak, 1e-12))) + push)) / 10
      let fitGain = try DSP.peakTrim(plugins, ceiling: -2) + push
      try setGain(&plugins, min(referenceGain, fitGain))
    }
    return try encoded(name, plugins)
  }

  func variants(
    _ k: Matrix, mode: ListeningMode, levels: [String], words: [String], label: String,
    model: String?, reference: Matrix?, device: Matrix, rear: Matrix?
  ) throws -> [Rendered] {
    var prefix = words
    if mode.name != "music" { prefix.append(mode.name.capitalized) }
    let spatial =
      speaker == nil && !binaural && !o.has("no-room") && !o.has("binaural-bass")
      && (mode.name != "stereo" || rear != nil)
    let room = spatial && space > 0 && (mode.space > 0 || rear != nil)
    let strength =
      isAtmos ? o.number("atmos", 0.75) : (o.has("surround") ? o.number("surround", 0.65) : 0)
    var result = [Rendered]()
    if levels.contains("fidelity") {
      var name = prefix + [o.has("binaural-bass") ? "Binaural Fidelity Bass" : "Fidelity"]
      if o.has("surround") { name.append("Surround") }
      if o.has("no-room") { name.append("No Room") }
      let target: Matrix
      if o.has("binaural-bass") {
        target = hybridBass(k)
      } else if let rear {
        target = try surround(k, rear, device, amount: strength)
      } else {
        target = k
      }
      result.append(
        try fidelity(
          name.joined(separator: " ") + " (\(label))", kernel: target, device: model,
          mode: mode.name, spatial: spatial, room: room, strength: strength))
    }
    let legacy = levels.filter { $0 != "fidelity" }
    guard !legacy.isEmpty else { return result }
    guard let reference else { throw DesignError("Missing loudness reference.") }
    let punchy = isAtmos && mode.name != "voice"
    let laptop = speaker == "laptop"
    let guarded = !laptop && !punchy
    let slow = !punchy && mode.leveler
    let dyn = punchy ? "none" : mode.dynamics
    var plugins = Plugins()
    if o.has("leveler") { plugins.append(try processor("autogain#0")) }
    let front: [String]
    switch dyn {
    case "voice":
      front = [
        "expander#0", "filter#0", "multiband_compressor#0", "compressor#1", "compressor#2",
        "deesser#0",
      ]
    case "game": front = ["filter#0", "multiband_compressor#0", "deesser#0"]
    case "gentle": front = ["filter#0", "multiband_compressor#0", "compressor#2", "deesser#0"]
    default: front = []
    }
    for key in front {
      var proc = try processor(key)
      if key == "expander#0" {
        proc.1.merge(["threshold": -60.0, "ratio": 1.4, "attack": 3.0, "release": 300.0]) { _, v in
          v
        }
      }
      if key == "multiband_compressor#0" && dyn != "voice" { proc.1["output-gain"] = -3.5 }
      plugins.append(proc)
    }
    if !punchy { plugins.append(try processor("loudness#0")) }
    plugins += try DSP.fitNativeEQ(k, spatial: spatial, room: room, surround: strength)
    if slow { plugins.append(try processor("compressor#3")) }
    if guarded { plugins.append(try processor("multiband_compressor#1")) }
    var lim = try processor("limiter#0")
    if punchy {
      lim.1.merge(["threshold": -0.5, "lookahead": 2.0, "attack": 1.0, "release": 30.0]) { _, v in v
      }
    }
    plugins += try [lim, processor("level_meter#0")]
    let gain = try DSP.matchedGain(
      kernel: k, reference: reference, dynamics: dyn, leveler: slow, guarded: guarded,
      punchy: punchy, laptop: laptop, processors: processors)
    for level in legacy {
      let offset = level == "balanced" ? -3.0 : (level == "clean" ? -9.2 : 0)
      let requested = push + offset
      let raw = (gain + requested) * 10
      let matched = (punchy ? raw.rounded(.toNearestOrEven) : ceil(raw)) / 10
      var chain = plugins
      if let model {
        try calibrate(
          &chain, model: model, mode: mode.name, offset: offset, maxInput: matched - requested)
      } else {
        let cap = try DSP.peakTrim(plugins, ceiling: -2)
        try setGain(&chain, min(matched, cap + requested))
      }
      let name =
        (prefix + (level == "loud" ? [] : [level.capitalized])).joined(separator: " ")
        + " (\(label))"
      result.append(try encoded(name, chain))
    }
    return result
  }

  func speakers(modes: [String], levels requested: [String]) throws -> [Rendered] {
    let laptop = speaker == "laptop"
    var curve = db("HP", laptop ? 100 : 20)
    if !laptop { curve = add(curve, bass(o.number("bass", 11) * 0.6)) }
    curve = add(curve, db("HS", 6000, o.number("treble", 0)))
    if let file = eqURL { curve = add(curve, try ASH.eqCurve(file)) }
    let h = try DSP.minPhase(curve, taps: 8192)
    let width = o.number("width", 1)
    let k = normalize([
      scale(h, 0.5 * (1 + width)), scale(h, 0.5 * (1 - width)), scale(h, 0.5 * (1 - width)),
      scale(h, 0.5 * (1 + width)),
    ])
    let label =
      o["name"]
      ?? ((speaker ?? "desktop")
        + (eqURL.map { ", " + $0.deletingPathExtension().lastPathComponent } ?? ""))
    return try modes.flatMap { mode in
      try variants(
        k, mode: ListeningMode(mode), levels: levels(for: mode, chosen: requested),
        words: ["Blend", "Speakers"], label: label, model: nil, reference: diagonal([1], [1]),
        device: [], rear: nil)
    }
  }
}

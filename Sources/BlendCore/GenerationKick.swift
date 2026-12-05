// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension PresetDesign {
  func savedBass(_ choice: String, model: String) throws -> Rendered {
    guard speaker == nil, isUniversal || model == "AirPods Max 2" else {
      throw DesignError("Saved bass profiles require Universal or AirPods Max 2.")
    }
    let variant = choice == "combined" ? "Combined Bass" : "Combined Bass Tactile"
    let prefix = "Blend Atmos Binaural Tight Kick Galaxy S26+ Vocals"
    let target = isUniversal ? "Universal" : "AirPods Max 2"
    let source = root.appendingPathComponent("presets/\(prefix) (AirPods Max 2, \(variant)).json")
    var plugins = try unpack(source)
    guard let primary = plugins.first?.1["input-gain"] as? Double else {
      throw DesignError("Saved bass profile lacks its primary EQ.")
    }
    if isUniversal {
      let measured = try deviceCurves(applePath)[0]
      let level = meanBand(measured, 500, 2000)
      let inverse = times(
        measured.map { clamp(level - $0, -6, 6) }, DSP.logWindow(10, 20, 15000, 21000))
      let fir = try DSP.minPhase(inverse, compute: compute)
      let matrix = diagonal(fir, fir)
      let release = "\(prefix) (Universal, \(variant))"
      let shared: Plugins
      if let fit = try verifiedFit(
        release, plugin: "equalizer#0", kernel: matrix, removeCalibration: false)
      {
        shared = [fit]
      } else {
        shared = try DSP.fitNativeEQ(matrix)
      }
      guard shared.count == 1, shared[0].0 == "equalizer#0" else {
        throw DesignError("Expected a shared stereo calibration.")
      }
      plugins.insert(shared[0], at: 1)
    }
    try setGain(&plugins, primary + push)
    return try encoded("\(prefix) (\(o["name"] ?? target), \(variant))", plugins)
  }

  func kick() throws -> Rendered {
    let device = try profile(deviceName ?? (eqURL == nil ? "AirPods Max" : "none"))
    if let profileName = o["bass-profile"] {
      return try savedBass(profileName, model: device.model)
    }
    let universal = speaker == nil && device.path == nil
    let eqOnly = universal || (speaker == nil && device.model == "AirPods Max 2")
    if (o.has("limiter") || o.has("no-limiter"))
      && !(isUniversal || (speaker == nil && device.model == "AirPods Max 2"))
    {
      throw DesignError("Limiter switches require AirPods Max 2 or Universal Tight Kick.")
    }
    let source = "Blend Atmos Binaural Sub Bass (AirPods Max)"
    let sourceURL = root.appendingPathComponent("kick-fix/irs/\(source).irs")
    let wav = try DSP.readWAV(sourceURL)
    guard wav.rate == 48000, wav.channels.count == 4,
      wav.channels.joined().contains(where: { $0 != 0 })
    else { throw DesignError("Tight Kick requires the four-channel 48 kHz Sub Bass reference.") }
    var original = try unpack(root.appendingPathComponent("kick-fix/output/\(source).json"))
    let originalGain = original[0].1["input-gain"] as? Double ?? 0
    original.removeAll {
      $0.0 == "equalizer#0" || (eqOnly && $0.0 == "multiband_compressor#1")
        || (eqOnly && !o.has("limiter") && $0.0 == "limiter#0")
    }
    if speaker != nil, let i = original.firstIndex(where: { $0.0 == "multiband_compressor#1" }),
      var band = original[i].1["band0"] as? Settings
    {
      band["makeup"] = 3.3
      original[i].1["band0"] = band
    }
    let portable = speaker != nil || device.path != applePath || eqURL != nil
    var base = wav.channels
    var label =
      speaker.map { $0 == "laptop" ? "Laptop Speakers" : "Desktop Speakers" } ?? device.model
    if portable { base = try portableKick(reference: base, device: device) }
    if let url = eqURL { label += ", " + url.deletingPathExtension().lastPathComponent }
    let aligned = try Timing.align(
      base, backend: compute, strict: true, laptop: speaker == "laptop", portable: portable)
    var k = aligned
    let s26 =
      o.has("galaxy-s26-plus")
      || (!o.has("samsung-mids") && (deviceName != nil || speaker != nil || eqURL != nil))
    let variant: String
    if o.has("original-mids") {
      variant = ""
    } else {
      let clear = o.has("clear-mids")
      variant =
        clear ? " Clear Mids" : (s26 ? " Galaxy S26+ Vocals" : " Galaxy Mids Voice Focus Plus")
      var mids =
        clear
        ? add(db("PK", 340, -1, 0.85), db("PK", 1700, 1.5, 0.85))
        : [
          db("PK", 300, -0.65, 0.9), db("PK", 400, -1, 1), db("PK", 1150, 1.9, 0.68),
          db("PK", 2350, 0.45, 1.35), db("PK", 2500, 0.67, 0.9), db("PK", 3300, -0.45, 1.1),
        ].reduce(flat(), add)
      mids = times(mids, DSP.logWindow(150, 240, 2600, 4800))
      if !clear {
        mids = add(mids, times(db("PK", 1800, 0.7, 0.95), DSP.logWindow(700, 1100, 2400, 3400)))
        mids = add(mids, times(db("HS", 6000, 0.6), DSP.logWindow(4000, 6400, 9000, 13000)))
        mids = add(mids, times(db("HS", 12000, 0.75), DSP.logWindow(7500, 12000, 22000, 24000)))
      }
      let voicing = try DSP.minPhase(mids, taps: 4096, compute: compute)
      k = k.map { DSP.convolve($0, voicing) }
      if !clear {
        let v =
          s26
          ? times(
            [db("PK", 1250, 1.4, 1.4), db("PK", 2330, 1.15, 1.3), db("PK", 4200, -0.8, 1.15)]
              .reduce(flat(), add), DSP.logWindow(550, 850, 4800, 6300))
          : times(db("PK", 1650, 0.85, 0.95), DSP.logWindow(650, 1050, 2050, 3200))
        var delta = try DSP.minPhase(v, taps: 4096, compute: compute)
        delta[0] -= 1
        for ear in 0..<2 {
          let center = scale(DSP.convolve(add(k[ear], k[ear + 2]), delta), 0.5)
          for path in [ear, ear + 2] { k[path] = add(padded(k[path], center.count), center) }
        }
      }
    }
    if !variant.isEmpty {
      let lags = try Timing.lag(k, compute)
      let tested = Timing.bands.indices.filter {
        Timing.bands[$0] >= (speaker == "laptop" ? 100 : 31.5) && Timing.bands[$0] <= 125
      }
      guard tested.allSatisfy({ abs(lags[$0]) < 0.5 }) else {
        throw DesignError("Vocal shaping exceeded the 0.5 ms Tight Kick timing limit.")
      }
    }
    if portable {
      var total = Array(repeating: 0.0, count: 4)
      var end = k[0].count
      for i in k[0].indices.reversed() {
        for p in 0..<4 { total[p] += abs(k[p][i]) }
        if max(total[0] + total[2], total[1] + total[3]) >= 1e-6 { break }
        end = i
      }
      k = k.map { Array($0.prefix(end)) }
    }
    label = o["name"] ?? label
    if o.has("limiter") { label += ", Limiter" }
    if o.has("no-limiter") { label += ", No Limiter" }
    let prefix = binaural || !portable ? "Blend Atmos Binaural Tight Kick" : "Blend Tight Kick"
    var name = "\(prefix)\(variant) (\(label))"
    if rate != 48000 {
      name += " [\(rate) Hz]"
      k = k.map { DSP.resampleIR($0, from: 48000, to: rate) }
    }
    k = k.map { $0.map { Double(Float($0)) } }
    let referenceModel = universal ? "Universal" : "AirPods Max 2"
    let release = prefix + variant + " (" + referenceModel + ")"
    let baseline =
      speaker == nil && variant == " Galaxy S26+ Vocals" && rate == 48000
      && eqURL == nil && device.factory == nil && (device.path == nil || device.path == applePath)
    let filters: Plugins
    if baseline,
      let fit = try verifiedFit(
        release, plugin: "midside_equalizer#0", kernel: k, removeCalibration: true)
    {
      filters = [fit]
    } else {
      filters = try DSP.fitNativeEQ(k, rate: rate)
    }
    var plugins = filters + original
    if speaker == nil {
      try calibrate(&plugins, model: device.model, mode: "music", rate: rate)
    } else {
      let trim = try DSP.peakTrim(
        filters,
        ceiling: original.first(where: { $0.0 == "limiter#0" })?.1["threshold"] as? Double ?? -1)
      try setGain(&plugins, min(trim, originalGain) + push)
    }
    return try encoded(name, plugins)
  }

  func portableKick(reference: Matrix, device: (model: String, path: String?, factory: String?))
    throws -> Matrix
  {
    let apps = try deviceCurves(applePath)
    let local = try eqURL.map(ASH.eqCurve)
    if speaker == nil && device.path == applePath {
      guard let local else { return reference }
      let filter = try DSP.minPhase(local, compute: compute)
      return reference.map { DSP.convolve($0, filter) }
    }
    let deviceDB = try deviceCurves(speaker == nil ? device.path : nil)
    let factory = try device.factory.map { try ASH.eqCurve(fileURL($0)) } ?? flat()
    if binaural {
      let inverse = try DSP.minPhase(scale(apps[0], -1), compute: compute)
      var base = normalize(reference.map { DSP.convolve($0, inverse) })
      for ear in 0..<2 {
        let curve = add(add(deviceDB[ear], factory), local ?? flat())
        let fir = try DSP.minPhase(curve, compute: compute)
        for path in [ear, ear + 2] { base[path] = DSP.convolve(base[path], fir) }
      }
      return base
    }
    let transition = DSP.frequencies.map {
      0.5 - 0.5 * cos(.pi * clamp(log2(max(1, $0) / 150), 0, 1))
    }
    let low = transition.map { 1 - $0 }
    let voice = add(add(try tone(atmos: true), punch("music")), db("PK", 2500, 1, 0.9))
    var bottom = DSP.magnitudeDB(reference[0])
    if speaker == "laptop" {
      bottom = add(
        db("PK", 150, 2, 1), times(db("PK", 125, 1.65, 1.05), DSP.logWindow(65, 95, 160, 280)))
    }
    var common = add(times(low, bottom), times(transition, voice))
    if let speaker { common = add(common, db("HP", speaker == "laptop" ? 100 : 20)) }
    var correction = [flat(), flat()]
    if speaker == nil, device.path != nil {
      let target = times(transition, try harman())
      for ear in 0..<2 {
        correction[ear] = subtract(add(deviceDB[ear], target), times(low, apps[ear]))
      }
      let mid = (meanBand(correction[0], 500, 2000) + meanBand(correction[1], 500, 2000)) / 2
      let bandwidth = DSP.logWindow(10, 20, 15000, 21000)
      correction = correction.map {
        times(subtract($0, scale(transition, mid)).map { clamp($0, -12, 6) }, bandwidth)
      }
    }
    common = add(common, factory)
    if var local {
      if speaker == "laptop" {
        local = zip(local, DSP.logWindow(70, 110, 23000, 24000)).map {
          min(0, $0.0) + max(0, $0.0) * $0.1
        }
      }
      common = add(common, local)
    }
    let ears = try correction.map { try DSP.minPhase(add($0, common), compute: compute) }
    return diagonal(ears[0], ears[1])
  }
}

extension PresetDesign {
  /// Keep a released tuning when its native sections still fit the newly designed
  /// impulse response. Checking before gain and bass calibration permits alternative
  /// trim and limiter choices while guarding against future measurement changes.
  func verifiedFit(_ name: String, plugin: String, kernel: Matrix, removeCalibration: Bool) throws
    -> (String, Settings)?
  {
    let url = root.appendingPathComponent("presets/\(name).json")
    guard FileManager.default.fileExists(atPath: url.path),
      var fit = try unpack(url).first(where: { $0.0 == plugin }),
      var count = fit.1["num-bands"] as? Int, (1...32).contains(count)
    else { return nil }
    let ms = fit.1["mid"] != nil
    let names = ms ? ["mid", "side"] : ["left", "right"]
    let n = DSP.powerOfTwo(max(96000, kernel[0].count))
    let spectrum = kernel.map { DSP.spectrum($0, n: n) }
    let grid = DSP.geom(10, 22000, 400).filter { (20...20000).contains($0) }
    let binOffsets = (-4...4).map { pow(2, Double($0) / 128) * Double(n) / 48000 }
    if removeCalibration {
      // This is the adaptive 125 Hz shelf, which is measured and applied again
      // by calibrate() with the selected model's bass allowance.
      for channel in names {
        let key = "band\(count-1)"
        guard var bank = fit.1[channel] as? [String: Settings], let b = bank[key],
          b["type"] as? String == "Lo-shelf", b["frequency"] as? Double == 125,
          (b["gain"] as? Double ?? 0) < 0
        else { return nil }
        bank.removeValue(forKey: key)
        fit.1[channel] = bank
      }
      count -= 1
      fit.1["num-bands"] = count
    }
    fit.1["input-gain"] = 0.0
    let output = fit.1["output-gain"] as? Double ?? 0
    for (ch, key) in names.enumerated() {
      guard let bank = fit.1[key] as? [String: Settings] else { return nil }
      var sections = [DSPBiquad]()
      for j in 0..<count {
        guard let b = bank["band\(j)"], let kind = b["type"] as? String else { return nil }
        if kind == "Off" { continue }
        guard let freq = b["frequency"] as? Double, let gain = b["gain"] as? Double,
          let q = b["q"] as? Double
        else { return nil }
        sections.append(DSPBiquad(kind, freq, gain, q, 48000))
      }
      func power(_ j: Int) -> Double {
        if !ms { return spectrum[ch * 3][j].power }
        if ch == 0 {
          return ((spectrum[0][j] + spectrum[2][j]).power + (spectrum[1][j] + spectrum[3][j]).power)
            / 2
        }
        return ((spectrum[0][j] - spectrum[2][j]).power + (spectrum[1][j] - spectrum[3][j]).power)
          / 2
      }
      var energy = 0.0
      for hz in grid {
        let z = DSP.oscillator(hz, 48000)
        let actual = sections.reduce(output) { $0 + $1.decibels(z) }
        let measured =
          binOffsets.reduce(0.0) { sum, ratio in
            let x = hz * ratio
            let i = Int(x)
            let alpha = x - Double(i)
            return sum + (1 - alpha) * power(i) + alpha * power(i + 1)
          } / Double(binOffsets.count)
        let delta = actual - 10 * log10(max(1e-12, measured))
        if abs(delta) > 0.65 { return nil }
        energy += delta * delta
      }
      if sqrt(energy / Double(grid.count)) > 0.25 { return nil }
    }
    return fit
  }
}

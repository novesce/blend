// SPDX-License-Identifier: GPL-3.0-only
import Foundation

private struct EQGroup {
  let midSide: Bool
  var bands: [[NativeBand]]
  func cascade(_ rate: Int, _ playback: Bool) -> [[DSPBiquad]] {
    bands.map { bank in bank.map { $0.coefficients(rate, playback) } }
  }
}

extension BlendDSP {
  private static func groups(_ plugins: [(String, [String: Any])]) throws -> ([EQGroup], Double) {
    var result = [EQGroup]()
    var gain = 0.0
    var previous: Bool?
    for (name, config) in plugins {
      if config["bypass"] as? Bool == true { continue }
      guard name.hasPrefix("equalizer#") || name.hasPrefix("midside_equalizer#") else {
        previous = nil
        continue
      }
      let ms = config["mid"] != nil
      guard let count = config["num-bands"] as? Int, (1...32).contains(count) else {
        throw DSPError("Invalid native EQ band count")
      }
      gain +=
        (config["output-gain"] as? Double ?? 0)
        + (result.isEmpty ? 0 : (config["input-gain"] as? Double ?? 0))
      if ms != previous { result.append(EQGroup(midSide: ms, bands: [[], []])) }
      let group = result.count - 1
      for (ear, key) in (ms ? ["mid", "side"] : ["left", "right"]).enumerated() {
        guard let bank = config[key] as? [String: Any] else {
          throw DSPError("Missing native EQ channel \(key)")
        }
        for i in 0..<count {
          guard let b = bank["band\(i)"] as? [String: Any], let kind = b["type"] as? String else {
            throw DSPError("Invalid native EQ band \(i)")
          }
          if kind == "Off" { continue }
          guard let hz = b["frequency"] as? Double, let gain = b["gain"] as? Double,
            let q = b["q"] as? Double,
            hz.isFinite, hz > 0, gain.isFinite, q.isFinite, q > 0
          else { throw DSPError("Invalid native EQ controls") }
          result[group].bands[ear].append(NativeBand(kind, hz, gain, q))
        }
      }
      previous = ms
    }
    return (result, gain)
  }
  private static func stereo(_ cascade: [[DSPBiquad]], _ z: FFTValue, _ midSide: Bool) -> Double {
    let a = cascade[0].reduce(FFTValue(1)) { $0 * $1.response(z) }
    let b = cascade[1].reduce(FFTValue(1)) { $0 * $1.response(z) }
    return midSide ? ((a + b).magnitude + (a - b).magnitude) / 2 : max(a.magnitude, b.magnitude)
  }
  /// Smallest common 125 Hz shelving cut that brings the bass-to-mid peak within the prescribed target.
  @discardableResult public static func shapeHeadphoneBass(
    _ plugins: inout [(String, [String: Any])],
    rate: Int = 48_000, target: Double = 5
  ) throws -> Double {
    let (banks, gain) = try groups(plugins)
    guard let primary = banks.first else { return 0 }
    let bass = geom(20, 140, 257)
    let mids = geom(400, 1500, 129)
    let z = (bass + mids).map { oscillator($0, rate) }
    var db = [Double](repeating: gain, count: z.count)
    for group in banks {
      let cascade = group.cascade(rate, false)
      for i in z.indices { db[i] += 20 * log10(max(1e-12, stereo(cascade, z[i], group.midSide))) }
    }
    func excess(_ gain: Double, _ count: Int) -> Double {
      let shelf = DSPBiquad("Lo-shelf", 125, gain, 0.7071, rate)
      let curve = z.indices.map { db[$0] + Double(count) * shelf.decibels(z[$0]) }
      return curve.prefix(bass.count).max()! - median(Array(curve.dropFirst(bass.count))) - target
    }
    if excess(0, 0) <= 0.02 { return 0 }
    guard let sections = (1...32).first(where: { excess(-24, $0) <= 0 }) else {
      throw DSPError("Bass correction exceeds the available native EQ range")
    }
    var low = -24.0
    var high = 0.0
    for _ in 0..<42 {
      let mid = (low + high) / 2
      if excess(mid, sections) > 0 { high = mid } else { low = mid }
    }
    let cut = floor(100 * low) / 100
    let band = NativeBand("Lo-shelf", 125, cut, 0.7071)
    let idx = plugins.firstIndex {
      ($0.0.hasPrefix("equalizer#") || $0.0.hasPrefix("midside_equalizer#"))
        && $0.1["bypass"] as? Bool != true
    }!
    var cfg = plugins[idx].1
    let count = cfg["num-bands"] as! Int
    let available = min(32 - count, sections)
    for channel in primary.midSide ? ["mid", "side"] : ["left", "right"] {
      var bank = cfg[channel] as! [String: Any]
      for k in count..<count + available { bank["band\(k)"] = band.dictionary }
      cfg[channel] = bank
    }
    cfg["num-bands"] = count + available
    plugins[idx].1 = cfg
    if sections > available {
      let names = Set(plugins.map(\.0))
      let head = plugins[idx].0.prefix { $0 != "#" }
      let instance = (0...names.count).first { !names.contains("\(head)#\($0)") }!
      let extras = [NativeBand](repeating: band, count: sections - available)
      plugins.insert(
        settings(extras, extras, midSide: primary.midSide, offset: 0, input: 0, instance: instance),
        at: idx + 1)
    }
    return rounded(-Double(sections) * cut, 2)
  }

  // The four polyphase branches of 4x Kaiser-windowed sinc reconstruction
  // include between-sample peaks as well as peaks at the original sample times.
  private static let interpolationPhases: [[Double]] = {
    let win = (-40...40).map { k -> Double in
      let t = Double(k) / 40
      let phase = Double.pi * Double(k) / 4
      return (k == 0 ? 1 : sin(phase) / phase) * besselI0(12 * sqrt(max(0, 1 - t * t)))
        / besselI0(12)
    }
    let scale = 4 / win.reduce(0, +)
    return (0..<4).map { p in stride(from: p, to: win.count, by: 4).map { win[$0] * scale } }
  }()

  private static func transientBound(_ bank: [[DSPBiquad]], _ ms: Bool) throws -> Double {
    let radius = bank.joined().map(\.poleRadius).max() ?? 0
    guard radius.isFinite, radius < 1 else {
      throw DSPError("Native EQ has an unstable playback pole")
    }
    let tail = ceil(48 / (1 - radius))
    guard tail < 4_000_000 else { throw DSPError("Native EQ has an excessively long impulse tail") }
    let length = max(128, Int(tail)) + 32
    let ir = bank.map { bands -> [Double] in
      var h = [Double](repeating: 0, count: length)
      h[16] = 1
      for s in bands {
        var d1 = 0.0
        var d2 = 0.0
        for i in h.indices {
          let x = h[i]
          let y = s.b0 * x + d1
          d1 = s.b1 * x + d2 - s.a1 * y
          d2 = s.b2 * x - s.a2 * y
          h[i] = y
        }
      }
      return h
    }
    var bound = 0.0
    for weights in interpolationPhases {
      var left = 0.0
      var right = 0.0
      for i in 0..<length {
        let t = i + 10
        var a = 0.0
        var b = 0.0
        for j in max(0, t - length + 1)..<min(weights.count, t + 1) {
          a += weights[j] * ir[0][t - j]
          b += weights[j] * ir[1][t - j]
        }
        if ms {
          left += max(abs(a), abs(b))
        } else {
          left += abs(a)
          right += abs(b)
        }
      }
      bound = max(bound, left, right)
    }
    return bound
  }
  public static func headroom(
    _ plugins: [(String, [String: Any])], rate: Int = 48_000, transients: Bool = false
  ) throws -> Double {
    let (banks, gain) = try groups(plugins)
    var total = pow(10, gain / 20)
    let z = transients ? [] : ([0] + geom(1, Double(rate) / 2, 8192)).map { oscillator($0, rate) }
    for group in banks {
      var bound = 0.0
      for playback in [false, true] {
        let bank = group.cascade(rate, playback)
        if transients {
          bound = max(bound, try transientBound(bank, group.midSide))
        } else {
          for f in z { bound = max(bound, stereo(bank, f, group.midSide)) }
        }
      }
      total *= bound
    }
    guard total.isFinite, total > 0 else {
      throw DSPError("Could not bound the native EQ playback gain")
    }
    return total
  }
  public static func peakTrim(
    _ plugins: [(String, [String: Any])], ceiling: Double, transients: Bool = false
  ) throws -> Double {
    let eqs = plugins.filter { $0.0.hasPrefix("equalizer#") || $0.0.hasPrefix("midside_equalizer#") }
    var bound = 0.0
    for rate in [44100, 48000, 88200, 96000, 176400, 192000] {
      let separateBounds = try eqs.reduce(1.0) { accumulated, plugin in
        accumulated * (try headroom([plugin], rate: rate, transients: transients))
      }
      bound = max(bound, separateBounds)
    }
    return floor(10 * (ceiling - 20 * log10(bound))) / 10
  }
}

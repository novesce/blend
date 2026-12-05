// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct DSPBiquad {
  let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

  init(
    _ kind: String, _ frequency: Double, _ gain: Double, _ q: Double, _ rate: Int,
    playback: Bool = false
  ) {
    func coefficients<T: BinaryFloatingPoint>(_ co: T, _ alpha: T, _ a: T) -> [Double] {
      let m = a + 1
      let n = a - 1
      let sa = 2 * a.squareRoot() * alpha
      let p: (T, T, T, T, T, T)
      switch kind {
      case "PK", "Bell":
        p = (1 + alpha * a, -2 * co, 1 - alpha * a, 1 + alpha / a, -2 * co, 1 - alpha / a)
      case "HP", "Hi-pass":
        p = ((1 + co) / 2, -(1 + co), (1 + co) / 2, 1 + alpha, -2 * co, 1 - alpha)
      case "LP", "Lo-pass": p = ((1 - co) / 2, 1 - co, (1 - co) / 2, 1 + alpha, -2 * co, 1 - alpha)
      case "LS", "Lo-shelf":
        let u = m - n * co
        let v = m + n * co
        p = (a * (u + sa), -2 * a * (m * co - n), a * (u - sa), v + sa, -2 * (m * co + n), v - sa)
      case "HS", "Hi-shelf":
        let u = m + n * co
        let v = m - n * co
        p = (a * (u + sa), -2 * a * (m * co + n), a * (u - sa), v + sa, -2 * (m * co - n), v - sa)
      case "NO": p = (1, -2 * co, 1, 1 + alpha, -2 * co, 1 - alpha)
      case "BP": p = (alpha, 0, -alpha, 1 + alpha, -2 * co, 1 - alpha)
      default: p = (1, 0, 0, 1, 0, 0)
      }
      let scale: T = 1 / p.3
      return [p.0, p.1, p.2, p.4, p.5].map { Double($0 * scale) }
    }
    let hz = min(frequency, Double(rate) * 0.49)
    let coeffs: [Double]
    if playback {
      let w = Float(2 * Double.pi) * Float(hz) / Float(rate)
      coeffs = coefficients(cos(w), sin(w) / (2 * Float(q)), Float(pow(10, gain / 20)).squareRoot())
    } else {
      let w = 2 * Double.pi * hz / Double(rate)
      coeffs = coefficients(cos(w), sin(w) / (2 * q), pow(10, gain / 40))
    }
    (b0, b1, b2, a1, a2) = (coeffs[0], coeffs[1], coeffs[2], coeffs[3], coeffs[4])
  }
  func response(_ z: FFTValue) -> FFTValue {
    let b = FFTValue(b0) + z * (FFTValue(b1) + z * FFTValue(b2))
    let a = FFTValue(1) + z * (FFTValue(a1) + z * FFTValue(a2))
    return b / a
  }
  func decibels(_ z: FFTValue) -> Double { 20 * log10(max(1e-12, response(z).magnitude)) }
  func db(at hz: Double, rate: Int) -> Double { decibels(BlendDSP.oscillator(hz, rate)) }
  var poleRadius: Double {
    let d = a1 * a1 - 4 * a2
    if d < 0 { return sqrt(a2) }
    return (abs(a1) + sqrt(d)) / 2
  }
}

struct NativeBand: Equatable {
  let kind: String, hz: Double, gain: Double, q: Double
  init(_ kind: String, _ hz: Double, _ gain: Double, _ q: Double) {
    self.kind = kind
    self.hz = BlendDSP.rounded(hz, 3)
    self.gain = BlendDSP.rounded(gain, 3)
    self.q = BlendDSP.rounded(q, 4)
  }
  var dictionary: [String: Any] {
    ["type": kind, "mode": "APO (DR)", "slope": "x1", "frequency": hz, "gain": gain, "q": q]
  }
  func coefficients(_ rate: Int, _ playback: Bool = false) -> DSPBiquad {
    DSPBiquad(kind, hz, gain, q, rate, playback: playback)
  }
}

extension BlendDSP {
  static func oscillator(_ hz: Double, _ rate: Int) -> FFTValue {
    let w = -2 * Double.pi * hz / Double(rate)
    return FFTValue(cos(w), sin(w))
  }
  public static func biquadDB(
    _ kind: String, frequency: Double, gain: Double = 0, q: Double = 0.7071
  ) -> [Double] {
    let s = DSPBiquad(kind, frequency, gain, q, rate)
    return frequencies.map { max(-60, s.db(at: $0, rate: rate)) }
  }
  static func settings(
    _ first: [NativeBand], _ second: [NativeBand], midSide: Bool,
    offset: Double, input: Double, instance: Int
  ) -> (String, [String: Any]) {
    let name = midSide ? "midside_equalizer" : "equalizer"
    let count = max(1, first.count, second.count)
    var cfg: [String: Any] = [
      "bypass": false, "mode": "IIR", "decramp": "Off", "num-bands": count,
      "split-channels": first != second, "balance": 0.0, "input-gain": input, "output-gain": offset,
    ]
    for (channel, bands) in zip(midSide ? ["mid", "side"] : ["left", "right"], [first, second]) {
      cfg["pitch-" + channel] = 0.0
      var bank = [String: [String: Any]]()
      for k in 0..<count {
        bank["band\(k)"] = k < bands.count ? bands[k].dictionary : ["type": "Off"]
      }
      cfg[channel] = bank
    }
    return ("\(name)#\(instance)", cfg)
  }

  /// Fit the mean power of the true-stereo matrix in narrow log-frequency bands.
  public static func fitNativeEQ(
    _ paths: [[Double]], rate: Int = 48_000, inputGain: Double = 0, instance: Int = 0,
    spatial: Bool = false, room: Bool = false, surround: Double = 0
  ) throws -> [(String, [String: Any])] {
    guard paths.count == 4, let frames = paths.first?.count, frames > 0, rate >= 8000,
      paths.allSatisfy({ $0.count == frames && $0.allSatisfy(\.isFinite) }),
      (0...1).contains(surround)
    else { throw DSPError("Expected four finite stereo impulse paths of equal length") }
    let effects = spatial ? spatialSettings(paths, rate: rate, room: room, surround: surround) : []
    let cross = effects.first(where: { $0.0 == "crossfeed#0" })?.1
    let ms =
      cross != nil || paths[1].contains(where: { $0 != 0 }) || paths[2].contains(where: { $0 != 0 })
    let n = powerOfTwo(max(2 * rate, frames))
    let bins = n / 2 + 1
    let h = paths.map { spectrum($0, n: n) }
    var channels = [[Double]](repeating: [Double](repeating: 0, count: bins), count: 4)
    for i in 0..<bins {
      let ll = h[0][i]
      let lr = h[1][i]
      let rl = h[2][i]
      let rr = h[3][i]
      channels[0][i] = ms ? ((ll + rl).power + (lr + rr).power) / 2 : ll.power
      channels[1][i] = ms ? ((ll - rl).power + (lr - rr).power) / 2 : rr.power
      channels[2][i] = ll.power + rl.power
      channels[3][i] = lr.power + rr.power
    }
    let hz = geom(10, min(22_000, 0.48 * Double(rate)), 400)
    let probes = (-4...4).map { pow(2, Double($0) / 128) * Double(n) / Double(rate) }
    let powers = channels.map { c in
      hz.map { f in probes.reduce(0) { $0 + sample(c, at: f * $1) } / 9 }
    }
    var db = powers.prefix(2).map { $0.map { rounded(10 * log10(max($0, 1e-12)), 3) } }
    if let cross {
      for i in hz.indices {
        let scale = crossResponse(hz[i], rate: rate, config: cross)
        db[0][i] -= 20 * log10(scale.0)
        db[1][i] -= 20 * log10(scale.1)
      }
    }
    var result =
      [fitChannels(hz, db: db, midSide: ms, rate: rate, input: inputGain, instance: instance)]
      + effects
    if ms {
      let ears = [2, 3].map { ear in
        hz.indices.map { i in
          let mean = (powers[2][i] + powers[3][i]) / 2
          return rounded(10 * log10(max(1e-6, mean > 1e-12 ? powers[ear][i] / mean : 1)), 3)
        }
      }
      if ears.joined().contains(where: { abs($0) >= 0.12 }) {
        result.append(
          fitChannels(hz, db: ears, midSide: false, rate: rate, input: 0, instance: instance))
      }
    }
    return result
  }

  private static func fitChannels(
    _ hz: [Double], db: [[Double]], midSide: Bool, rate: Int, input: Double, instance: Int
  ) -> (String, [String: Any]) {
    let ref: [Double]
    if db[1].max()! - db[1].min()! < 0.04 {
      ref = db[1]
    } else {
      ref = hz.indices.filter { (300...4000).contains(hz[$0]) }.flatMap { [db[0][$0], db[1][$0]] }
    }
    let offset = rounded(min(36, max(-36, median(ref))), 3)
    let curves = db.map { $0.map { rounded($0 - offset, 3) } }
    let delta = zip(curves[0], curves[1]).map(-)
    let maxDelta = delta.map(abs).max()!
    let shared = maxDelta > 0 && maxDelta < 12
    let fitter = NativeFitter(hz: hz, rate: rate)
    let second = fitter.fit(curves[1], limit: shared ? 24 : 32)
    let first: [NativeBand]
    if maxDelta == 0 {
      first = second
    } else if shared {
      first = second + fitter.fit(delta, limit: 32 - second.count)
    } else {
      first = fitter.fit(curves[0], limit: 32)
    }
    return settings(
      first, second, midSide: midSide, offset: offset, input: input, instance: instance)
  }
}

private struct NativeFitter {
  let hz: [Double], z: [FFTValue], weights: [Double], rate: Int, maxFrequency: Double
  let candidates: [(NativeBand, [Double], Double)]
  init(hz: [Double], rate: Int) {
    self.hz = hz
    self.rate = rate
    let positions = hz.map { BlendDSP.oscillator($0, rate) }
    let w = hz.map { $0 < 23 || $0 > 20_000 ? 0.28 : 1.0 }
    z = positions
    weights = w
    let maximum = min(22_000, 0.46 * Double(rate))
    maxFrequency = maximum
    let centers = BlendDSP.geom(30, maximum, 92)
    var library = [(NativeBand, [Double], Double)]()
    for (kind, qs) in [
      ("Bell", [0.55, 1.1, 2.3, 4.8, 8]), ("Lo-shelf", [0.7071]), ("Hi-shelf", [0.7071]),
    ] {
      for q in qs {
        for f in centers {
          let candidate = NativeBand(kind, f, 1, q)
          let filter = candidate.coefficients(rate)
          let shape = positions.indices.map { filter.decibels(positions[$0]) * w[$0] }
          library.append((candidate, shape, sqrt(shape.reduce(0) { $0 + $1 * $1 })))
        }
      }
    }
    candidates = library
  }

  func curve(_ band: NativeBand) -> [Double] {
    let s = band.coefficients(rate)
    return z.map(s.decibels)
  }
  func norm(_ values: [Double]) -> Double {
    sqrt(values.indices.reduce(0) { $0 + pow(values[$1] * weights[$1], 2) })
  }
  func fit(_ target: [Double], limit: Int) -> [NativeBand] {
    guard limit > 0 else { return [] }
    if target.max()! - target.min()! < 0.04 {
      let gain = target.reduce(0, +) / Double(target.count)
      if abs(gain) < 0.03 { return [] }
      if abs(gain) <= 24, limit >= 2 {
        return ["Lo-shelf", "Hi-shelf"].map { NativeBand($0, 1000, gain, 0.7071) }
      }
    }
    var residual = target
    var bands = [NativeBand]()
    if BlendDSP.interpolate(hz, target, at: [20])[0] - target[0] > 6 {
      let bass = hz.indices.filter { (30...1000).contains(hz[$0]) }.map { target[$0] }.sorted()
      let top = BlendDSP.sample(bass, at: 0.9 * Double(bass.count - 1))
      bands.append(
        NativeBand(
          "Hi-pass", min(1000, max(10, hz[0] * pow(10, (top - target[0]) / 40))), 0, 0.7071))
    }
    if bands.count < limit,
      BlendDSP.interpolate(hz, target, at: [hz.last! / 1.5])[0] - target.last! > 12
    {
      bands.append(NativeBand("Lo-pass", hz.last! / 2, 0, 0.7071))
    }
    for band in bands { residual = zip(residual, curve(band)).map(-) }
    while bands.count < limit {
      let wr = zip(residual, weights).map(*)
      if wr.map(abs).max()! < 0.33 { break }
      var score = -1.0
      var best = 0
      var gain = 0.0
      for (i, c) in candidates.enumerated() {
        var dot = 0.0
        for k in wr.indices { dot += c.1[k] * wr[k] }
        if abs(dot) / c.2 > score {
          score = abs(dot) / c.2
          best = i
          gain = dot / (c.2 * c.2)
        }
      }
      let c = candidates[best].0
      let b = refine(NativeBand(c.kind, c.hz, min(22, max(-22, gain)), c.q), target: residual)
      let after = zip(residual, curve(b)).map(-)
      if abs(b.gain) < 0.04 || norm(after) >= norm(residual) - 0.01 { break }
      bands.append(b)
      residual = after
      if bands.count % 6 == 0 || bands.count == limit {
        for i in bands.indices {
          let desired = zip(residual, curve(bands[i])).map(+)
          let updated = refine(bands[i], target: desired)
          let next = zip(desired, curve(updated)).map(-)
          if norm(next) < norm(residual) {
            bands[i] = updated
            residual = next
          }
        }
      }
    }
    return bands
  }

  // Damped least squares in log-frequency and log-Q. Evaluate actual RBJ sections
  // at every step; only accept updates which reduce weighted spectral error.
  func refine(_ initial: NativeBand, target: [Double]) -> NativeBand {
    let cutoff = initial.kind.hasSuffix("-pass")
    let dimensions = cutoff ? 2 : 3
    let lo = [log(cutoff ? 10.0 : 30.0), log(0.35), -24]
    let hi = [log(maxFrequency), log(9.0), 24]
    func limit(_ p: [Double]) -> [Double] { p.indices.map { max(lo[$0], min(p[$0], hi[$0])) } }
    func physical(_ p: [Double]) -> (Double, Double, Double) {
      let fc = exp(p[0])
      return (fc, cutoff ? 0 : p[2], min(exp(p[1]), max(1, fc / 40)))
    }
    func error(_ p: [Double]) -> [Double] {
      let (f, g, q) = physical(p)
      let s = DSPBiquad(initial.kind, f, g, q, rate)
      return z.indices.map { (s.decibels(z[$0]) - target[$0]) * weights[$0] }
    }
    var p = limit([log(initial.hz), log(initial.q), initial.gain])
    var residual = error(p)
    var lambda = 0.01
    for _ in 0..<24 {
      let cost = residual.reduce(0) { $0 + $1 * $1 }
      var jacobian = [[Double]]()
      for j in 0..<dimensions {
        var probe = p
        probe[j] += 1e-5
        let e = error(probe)
        jacobian.append(e.indices.map { (e[$0] - residual[$0]) / 1e-5 })
      }
      var system = [[Double]](
        repeating: [Double](repeating: 0, count: dimensions + 1), count: dimensions)
      for j in 0..<dimensions {
        let row = jacobian[j]
        for k in 0..<dimensions { for i in row.indices { system[j][k] += row[i] * jacobian[k][i] } }
        system[j][j] += lambda * max(1e-6, system[j][j])
        for i in row.indices { system[j][dimensions] -= row[i] * residual[i] }
      }
      for j in 0..<dimensions {
        let pivot = (j..<dimensions).max { abs(system[$0][j]) < abs(system[$1][j]) }!
        system.swapAt(j, pivot)
        let scale = system[j][j]
        if abs(scale) < 1e-20 { break }
        for k in j...dimensions { system[j][k] /= scale }
        for i in 0..<dimensions where i != j {
          let a = system[i][j]
          for k in j...dimensions { system[i][k] -= a * system[j][k] }
        }
      }
      var next = p
      for k in 0..<dimensions { next[k] += system[k][dimensions] }
      next = limit(next)
      let proposed = error(next)
      let newCost = proposed.reduce(0) { $0 + $1 * $1 }
      if newCost < cost {
        residual = proposed
        p = next
        lambda = max(1e-9, lambda / 3)
        if cost - newCost < max(1e-10, 1e-5 * cost) { break }
      } else {
        lambda *= 8
        if lambda > 1e10 { break }
      }
    }
    let (f, g, q) = physical(p)
    return NativeBand(initial.kind, f, g, q)
  }
}

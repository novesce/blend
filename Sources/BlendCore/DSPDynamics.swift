// SPDX-License-Identifier: GPL-3.0-only
import Foundation

// Offline, stereo, 48 kHz signal model used to set input gains for the matched
// output levels. EasyEffects handles the actual playback dynamics.
enum LevelCalibration {
  typealias Stereo = [[Double]]
  static let fs = 48_000, step = 16
  static func amplitude(_ db: Double) -> Double { exp(db * (log(10) / 20)) }
  static func amplified(_ x: Stereo, _ gain: Double) -> Stereo {
    x.map { channel in channel.map { $0 * gain } }
  }
  static func filtered(_ x: [Double], _ s: [Double]) -> [Double] {
    var out = x
    var s1 = 0.0
    var s2 = 0.0
    for i in x.indices {
      let y = s[0] * x[i] + s1
      s1 = s[1] * x[i] - s[3] * y + s2
      s2 = s[2] * x[i] - s[4] * y
      out[i] = y
    }
    return out
  }
  static func cutoff(_ x: [Double], _ hz: Double, high: Bool = false, q: Double = sqrt(0.5))
    -> [Double]
  {
    let s = DSPBiquad(high ? "HP" : "LP", hz, 0, q, fs)
    return filtered(x, [s.b0, s.b1, s.b2, s.a1, s.a2])
  }
  static func bandpass(_ x: [Double], _ lo: Double, _ hi: Double) -> [Double] {
    let l = tan(.pi * lo / Double(fs))
    let h = tan(.pi * hi / Double(fs))
    let bw = h - l
    let p = FFTValue(-bw * sqrt(0.5) / 2, bw * sqrt(0.5) / 2)
    let disc = p * p - FFTValue(l * h)
    let root = FFTValue(sqrt((disc.magnitude + disc.r) / 2), -sqrt((disc.magnitude - disc.r) / 2))
    let poles = [p + root, p - root].map { (FFTValue(1) + $0) / (FFTValue(1) - $0) }
    let cf = osc(atan(sqrt(l * h)) / Double.pi)
    let z = FFTValue(cf.r, -cf.i)
    var out = x
    for (i, pole) in poles.enumerated() {
      let b = Double(i == 0 ? 2 : -2)
      let den = FFTValue(1) - FFTValue(2 * pole.r) * z + FFTValue(pole.power) * z * z
      let g = (den / (FFTValue(1) + FFTValue(b) * z + z * z)).magnitude
      out = filtered(out, [g, b * g, g, -2 * pole.r, pole.power])
    }
    return out
  }
  static func osc(_ cycles: Double) -> FFTValue {
    FFTValue(cos(2 * .pi * cycles), sin(2 * .pi * cycles))
  }

  static let kWeights = [
    [1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585],
    [1.0, -2, 1, -1.99004745483398, 0.99007225036621],
  ]
  // Fourth-order Butterworth 300–4000 Hz bandpass at the reference rate.
  static let midWeights = [
    [
      0.0019625834485891766, 0.003925166897178353, 0.0019625834485891766, -1.2828066225655128,
      0.4317488602560051,
    ],
    [1, 2, 1, -1.4936189502864712, 0.7164558489644023],
    [1, -2, 1, -1.9208965767277966, 0.9228361685737493],
    [1, -2, 1, -1.9720092918878296, 0.973582972404299],
  ]
  static func loudness(_ x: Stereo) -> Double {
    let n = x[0].count
    let block = fs * 4 / 10
    let hop = fs / 10
    guard n >= block else { return -.infinity }
    var c = [Double](repeating: 0, count: n + 1)
    for channel in x {
      let y = kWeights.reduce(channel, filtered)
      for i in y.indices { c[i + 1] += y[i] * y[i] }
    }
    for i in 0..<n { c[i + 1] += c[i] }
    let energy = stride(from: 0, through: n - block, by: hop).map {
      (c[$0 + block] - c[$0]) / Double(block)
    }
    let audible = energy.filter { $0 > pow(10, (-70 + 0.691) / 10) }
    guard !audible.isEmpty else { return -.infinity }
    let relative = audible.reduce(0, +) / Double(audible.count) * 0.1
    let gated = audible.filter { $0 > relative }
    return 10 * log10(gated.reduce(0, +) / Double(gated.count)) - 0.691
  }
  static func perceived(_ x: Stereo) -> Double {
    var sum = 0.0
    for channel in x {
      let mid = midWeights.reduce(channel, filtered)
      sum += mid.reduce(0) { $0 + $1 * $1 }
    }
    return 0.5 * (loudness(x) + 10 * log10(sum / Double(x.count * x[0].count) + 1e-30))
  }
  static func through(_ k: [[Double]], _ x: Stereo) -> Stereo {
    let length = x[0].count
    let n = BlendDSP.powerOfTwo(length + k[0].count - 1)
    let inputs = x.map { BlendDSP.spectrum($0, n: n) }
    return (0..<2).map { ear in
      var y = [FFTValue](repeating: FFTValue(), count: n)
      for input in 0..<2 {
        let path = k[2 * input + ear]
        if !path.contains(where: { $0 != 0 }) { continue }
        let h = BlendDSP.spectrum(path, n: n)
        for i in y.indices { y[i] = y[i] + inputs[input][i] * h[i] }
      }
      BlendDSP.fft(&y, inverse: true)
      return y.prefix(length).map(\.r)
    }
  }
  static let phases: [[Double]] = {
    let beta = 8.6
    let win = (-40...40).map { k -> Double in
      let t = Double(k) / 40
      let w = Double.pi * Double(k) / 4
      return (k == 0 ? 1 : sin(w) / w) * BlendDSP.besselI0(beta * sqrt(max(0, 1 - t * t)))
        / BlendDSP.besselI0(beta)
    }
    let scale = 4 / win.reduce(0, +)
    return (0..<4).map { p in stride(from: p, to: 81, by: 4).map { win[$0] * scale } }
  }()
  static func peaks(_ x: Stereo) -> [Double] {
    let n = x[0].count
    var blocks = [Double](repeating: 0, count: (n + step - 1) / step)
    for y in x {
      let padded = [Double](repeating: 0, count: 10) + y + [Double](repeating: 0, count: 10)
      for k in 0..<n {
        var peak = abs(y[k])
        for taps in phases {
          var interp = 0.0
          for j in taps.indices { interp += taps[j] * padded[k + 20 - j] }
          peak = max(peak, abs(interp))
        }
        let i = k / step
        blocks[i] = max(blocks[i], peak)
      }
    }
    return blocks
  }
  // Five-millisecond lookahead plus exponential release at the 3 kHz control rate.
  static func limit(
    _ peaks: [Double], gain: Double = 1, threshold: Double, look: Double, release: Double
  ) -> [Double] {
    let limit = amplitude(threshold)
    let half = max(1, Int((look * 3).rounded(.toNearestOrEven)))
    let a = exp(-Double(step) / (release * 48))
    var result = [Double](repeating: 1, count: peaks.count)
    var smoothed = 1.0
    var deque = [Int](repeating: 0, count: peaks.count)
    var first = 0
    var last = 0
    var pending = 0
    for i in peaks.indices {
      while pending < min(peaks.count, i + half + 1) {
        while last > first && peaks[deque[last - 1]] < peaks[pending] { last -= 1 }
        deque[last] = pending
        last += 1
        pending += 1
      }
      while first < last && deque[first] < i - half { first += 1 }
      let required = min(1, limit / max(1e-12, peaks[deque[first]] * gain))
      smoothed = required < smoothed ? required : required + (smoothed - required) * a
      result[i] = smoothed
    }
    return result
  }
  static func limited(_ x: Stereo, _ gains: [Double], gain: Double = 1) -> Stereo {
    x.map { channel in channel.indices.map { channel[$0] * gain * gains[$0 / step] } }
  }
  static func meanReduction(_ gains: [Double]) -> Double {
    -20 / log(10) * gains.reduce(0) { $0 + log($1) } / Double(gains.count)
  }
  static func compression(
    _ power: [Double], threshold: Double, ratio: Double, knee: Double, attack: Double,
    release: Double, rms: Double, look: Double = 0
  ) -> [Double] {
    let width = min(power.count, max(1, Int(rms * 48)))
    var integral = [0.0]
    integral.reserveCapacity(power.count + 1)
    for v in power { integral.append(integral.last! + v) }
    let c = log(1 - sqrt(0.5))
    let aa = exp(c / max(attack * 3, 1e-3))
    let ar = exp(c / max(release * 3, 1e-3))
    var envelope = sqrt(max(0, integral[width] / Double(width)))
    var curve = [Double]()
    let w = abs(knee)
    let ratioGain = 1 - 1 / ratio
    for k in stride(from: step - 1, to: power.count, by: step) {
      let end = max(k + 1, width)
      let v = sqrt(max(0, (integral[end] - integral[end - width]) / Double(width)))
      envelope = v + (envelope - v) * (v > envelope ? aa : ar)
      let over = 20 * log10(envelope + 1e-9) - threshold
      let reduction = over <= -w ? 0 : (over >= w ? over : (over + w) * (over + w) / (4 * w))
      curve.append(-ratioGain * reduction)
    }
    let offset = Int(look * 48)
    return power.indices.map { k in
      let pos = Double(min(power.count - 1, k + offset) - (step - 1)) / Double(step)
      return BlendDSP.sample(curve, at: pos)
    }
  }
  static func voice(_ input: Stereo, _ config: [String: Any]) -> Stereo {
    func v(_ key: String) -> Double { config[key] as? Double ?? 0 }
    var side = zip(input[0], input[1]).map { ($0 + $1) / 2 }
    if config["hpf-mode"] as? String != "Off" {
      side = cutoff(side, v("hpf-frequency"), high: true)
    }
    if config["lpf-mode"] as? String != "Off" { side = cutoff(side, v("lpf-frequency")) }
    let rms = (config["sidechain"] as? [String: Any])?["reactivity"] as? Double ?? 10
    let comp = compression(
      side.map { $0 * $0 }, threshold: v("threshold"), ratio: v("ratio"), knee: v("knee"),
      attack: v("attack"), release: v("release"), rms: rms)
    let dry = v("dry") > -80 ? amplitude(v("dry")) : 0
    let output = amplitude(v("output-gain"))
    let gain = comp.map {
      (dry + (v("wet") > -80 ? amplitude($0 + v("makeup") + v("wet")) : 0)) * output
    }
    return input.map { zip($0, gain).map(*) }
  }

  static func post(_ input: Stereo, leveler: Bool, guarded: Bool) -> Stereo {
    var y = input
    if leveler {
      let det = y.map { cutoff($0, 100, high: true) }
      let power = zip(det[0], det[1]).map { max($0 * $0, $1 * $1) }
      let g = compression(
        power, threshold: -10, ratio: 2, knee: 3, attack: 300, release: 2000, rms: 250
      ).map(amplitude)
      y = y.map { zip($0, g).map(*) }
    }
    if guarded {
      var rest = y
      var parts = [[Double]](repeating: [Double](repeating: 0, count: y[0].count), count: 2)
      func split(_ x: Stereo, _ f: Double, _ high: Bool) -> Stereo {
        x.map { cutoff(cutoff($0, f, high: high), f, high: high) }
      }
      for (i, f) in [80.0, 120.0].enumerated() {
        var lo = split(rest, f, false)
        rest = split(rest, f, true)
        if i == 0 {
          lo = zip(split(lo, 120, false), split(lo, 120, true)).map { zip($0, $1).map(+) }
        }
        let det = lo.map { cutoff(cutoff($0, i == 0 ? 20 : 80, high: true), f) }
        let power = zip(det[0], det[1]).map { max($0 * $0, $1 * $1) }
        let gain = compression(
          power, threshold: i == 0 ? -12 : -14, ratio: i == 0 ? 4 : 2, knee: 6, attack: 10,
          release: i == 0 ? 200 : 150, rms: i == 0 ? 20 : 15, look: 20
        ).map(amplitude)
        for c in 0..<2 { for k in gain.indices { parts[c][k] += lo[c][k] * gain[k] } }
      }
      y = zip(parts, rest).map { zip($0, $1).map(+) }
    }
    return limited(y, limit(peaks(y), threshold: -1, look: 5, release: 20))
  }
}

extension BlendDSP {
  static func matchedGain(
    kernel: [[Double]], reference: [[Double]], dynamics: String, leveler: Bool,
    guarded: Bool, punchy: Bool, laptop: Bool, processors: [String: [String: Any]]
  ) throws -> Double {
    typealias L = LevelCalibration
    guard kernel.count == 4, reference.count == 4, !kernel[0].isEmpty, !reference[0].isEmpty,
      kernel.allSatisfy({ $0.count == kernel[0].count }),
      reference.allSatisfy({ $0.count == reference[0].count })
    else {
      throw DSPError("Level calibration requires complete four-path responses")
    }
    let audio = L.programmes
    let ref = audio.map { input in
      let y = L.through(reference, input)
      let limiter = L.limit(L.peaks(y), threshold: -1, look: 2, release: 20)
      return L.perceived(L.limited(y, limiter))
    }
    let pre = try audio.map { input -> [[Double]] in
      var x = input
      let keys =
        dynamics == "voice"
        ? ["compressor#1", "compressor#2"] : (dynamics == "gentle" ? ["compressor#2"] : [])
      for key in keys {
        guard let config = processors[key] else {
          throw DSPError("Missing level calibration processor \(key)")
        }
        x = L.voice(x, config)
      }
      return L.through(kernel, x)
    }
    if punchy {
      let peaks = pre.map(L.peaks)
      var best = -6.0
      for i in -60...40 {
        let gain = Double(i) / 10
        let scale = L.amplitude(gain)
        let reductions = peaks.map {
          L.limit($0, gain: scale, threshold: -0.5, look: 2, release: 30)
        }
        if L.meanReduction(reductions[3]) > 1.5
          || max(L.meanReduction(reductions[0]), L.meanReduction(reductions[5])) > 6.5
        {
          break
        }
        best = gain
        if [3, 4, 2, 6].allSatisfy({
          L.perceived(L.limited(pre[$0], reductions[$0], gain: scale)) >= ref[$0] - 0.1
        }) {
          break
        }
      }
      return best
    }
    func matches(_ gain: Double) -> Bool {
      let scale = L.amplitude(gain)
      return pre.indices.allSatisfy { i in
        let out = L.post(L.amplified(pre[i], scale), leveler: leveler, guarded: guarded)
        return L.perceived(out) >= ref[i] - (i == 0 || i == 5 ? 0.7 : 0.3)
      }
    }
    var low = -20.0
    var high = 12.0
    if matches(low) {
      high = low
    } else if matches(high) {
      while high - low > 0.05 {
        let mid = (low + high) / 2
        if matches(mid) { high = mid } else { low = mid }
      }
    }
    return high - (laptop ? 3 : 0)
  }
}

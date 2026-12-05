// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension BlendDSP {
  static func crossResponse(_ hz: Double, rate: Int, config: [String: Any]) -> (Double, Double) {
    let feed = config["feed"] as? Double ?? 9
    let cutoff = Double(config["fcut"] as? Int ?? 700)
    let lowDB = -3 - 5 * feed / 6
    let crossDC = pow(10, lowDB / 20)
    let directDC = pow(10, (lowDB + feed) / 20)
    let depth = 1 - directDC
    let shelf = cutoff * pow(2, (lowDB - 20 * log10(depth)) / 12)
    let low = exp(-2 * .pi * cutoff / Double(rate))
    let high = exp(-2 * .pi * shelf / Double(rate))
    let z = oscillator(hz, rate)
    let one = FFTValue(1)
    let cross = FFTValue(crossDC * (1 - low)) / (one - FFTValue(low) * z)
    let direct = one - FFTValue(depth * (1 - high)) / (one - FFTValue(high) * z)
    return (
      (direct + cross).magnitude / (directDC + crossDC),
      (direct - cross).magnitude / (directDC + crossDC)
    )
  }

  // Convert a two-pole Butterworth prototype to a bandpass and use the bilinear
  // transform. This preserves the speech-band arrival estimates at each graph rate.
  private static func speechBand(_ paths: [[Double]], rate: Int) -> [[Double]] {
    let fs = Double(rate)
    let a = tan(.pi * 350 / fs)
    let b = tan(.pi * min(5000, fs * 0.45) / fs)
    let bw = b - a
    let center = sqrt(a * b)
    let root = sqrt(0.5)
    let p = FFTValue(-root * bw / 2, root * bw / 2)
    let square = p * p - FFTValue(center * center)
    let t = sqrt((square.magnitude + square.r) / 2)
    let u = sqrt(max(0, (square.magnitude - square.r) / 2)) * (square.i < 0 ? -1 : 1)
    let poles = [p + FFTValue(t, u), p - FFTValue(t, u)].map {
      (FFTValue(1) + $0) / (FFTValue(1) - $0)
    }
    let z = oscillator(atan(center) * fs / .pi, rate)
    var gain = 1.0
    for (index, pole) in poles.enumerated() {
      let den = FFTValue(1) - FFTValue(2 * pole.r) * z + FFTValue(pole.power) * z * z
      let num = FFTValue(1) + FFTValue(index == 0 ? 2 : -2) * z + z * z
      gain *= (den / num).magnitude
    }
    return paths.map { x in
      var y = x
      for (index, pole) in poles.enumerated() {
        var s1 = 0.0
        var s2 = 0.0
        let b = index == 0 ? gain : 1.0
        let b1 = b * (index == 0 ? 2 : -2)
        for k in y.indices {
          let v = y[k]
          let sample = b * v + s1
          s1 = b1 * v + s2 + 2 * pole.r * sample
          s2 = b * v - pole.power * sample
          y[k] = sample
        }
      }
      return y
    }
  }
  static func spatialSettings(_ paths: [[Double]], rate: Int, room: Bool, surround: Double) -> [(
    String, [String: Any]
  )] {
    let band = speechBand(paths, rate: rate)
    let n = paths[0].count
    func samples(_ seconds: Double) -> Int {
      Int((seconds * Double(rate)).rounded(.toNearestOrEven))
    }
    let power = (0..<n).map { band[0][$0] * band[0][$0] + band[3][$0] * band[3][$0] }
    guard let maxPower = power.max(), maxPower > 0,
      let start = power.firstIndex(where: { $0 >= 0.1 * maxPower })
    else { return [] }
    let early = max(0, start - samples(0.001))..<min(n, start + samples(0.006))
    var directPower = 0.0
    var crossPower = 0.0
    for (direct, cross) in [(0, 1), (3, 2)] {
      let d = band[direct]
      let c = band[cross]
      let total = early.reduce(0) { $0 + d[$1] * d[$1] }
      let scale = total > 0 ? early.reduce(0) { $0 + d[$1] * c[$1] } / total : 0
      directPower += total
      crossPower += early.reduce(0) { $0 + pow(c[$1] - d[$1] * scale, 2) }
    }
    var result = [(String, [String: Any])]()
    let ratio = directPower > 0 ? crossPower / directPower : 0
    if ratio >= 0.01 {
      let feed = (min(11, max(5, -10 * log10(ratio))) + 4 * surround).rounded(.toNearestOrEven)
      result.append(
        (
          "crossfeed#0",
          ["bypass": false, "input-gain": -24.0, "output-gain": 24.0, "fcut": 700, "feed": feed]
        ))
    }
    guard room else { return result }
    let cumulative = [0, 1].map { ear -> [Double] in
      var x = [0.0]
      x.reserveCapacity(n + 1)
      for k in 0..<n { x.append(x[k] + pow(band[ear][k], 2) + pow(band[ear + 2][k], 2)) }
      return x
    }
    let width = max(1, samples(0.001))
    var index = 0
    for (begin, end, cap) in [(0.008, 0.024, -20.0), (0.024, 0.055, -25.0), (0.055, 0.130, -32.0)] {
      let lo = start + samples(begin)
      let hi = min(n - width + 1, start + samples(end))
      guard lo < hi else { continue }
      var wet = [Double]()
      var times = [Double]()
      var maximum = 0.0
      for sum in cumulative {
        var best = lo
        var peak = 0.0
        for i in lo..<hi where sum[i + width] - sum[i] > peak {
          best = i
          peak = sum[i + width] - sum[i]
        }
        let direct = sum[min(n, start + samples(0.006))]
        let ratio = direct > 0 ? peak / direct : 0
        maximum = max(maximum, ratio)
        wet.append(rounded(min(cap, max(-80.01, 10 * log10(max(1e-10, ratio)))), 2))
        times.append(rounded((Double(best - start) + Double(width) / 2) * 1000 / Double(rate), 2))
      }
      guard maximum >= 1e-5 else { continue }
      let trim = floor(-2000 * log10(1 + pow(10, wet.max()! / 20))) / 100
      result.append(
        (
          "delay#\(index)",
          [
            "bypass": false, "input-gain": 0.0, "output-gain": trim,
            "mode-l": "Time", "mode-r": "Time", "dry-l": 0.0, "dry-r": 0.0, "wet-l": wet[0],
            "wet-r": wet[1],
            "time-l": times[0], "time-r": times[1], "invert-phase-l": false,
            "invert-phase-r": false,
          ]
        ))
      index += 1
    }
    return result
  }
}

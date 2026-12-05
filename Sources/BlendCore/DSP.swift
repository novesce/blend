// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct DSPError: LocalizedError, CustomStringConvertible {
  let description: String
  init(_ message: String) { description = message }
  var errorDescription: String? { description }
}

struct FFTValue: Sendable {
  var r: Double
  var i: Double
  init(_ r: Double = 0, _ i: Double = 0) {
    self.r = r
    self.i = i
  }
  var power: Double { r * r + i * i }
  var magnitude: Double { hypot(r, i) }
  static func + (a: Self, b: Self) -> Self { Self(a.r + b.r, a.i + b.i) }
  static func - (a: Self, b: Self) -> Self { Self(a.r - b.r, a.i - b.i) }
  static func * (a: Self, b: Self) -> Self { Self(a.r * b.r - a.i * b.i, a.r * b.i + a.i * b.r) }
  static func / (a: Self, b: Self) -> Self {
    let scale = b.power
    return Self((a.r * b.r + a.i * b.i) / scale, (a.i * b.r - a.r * b.i) / scale)
  }
}

public enum BlendDSP {
  public static let rate = 48_000
  public static let fftSize = 65_536
  public static let frequencies = (0...fftSize / 2).map {
    Double($0) * Double(rate) / Double(fftSize)
  }
  static func powerOfTwo(_ n: Int) -> Int {
    n <= 1 ? 1 : 1 << (Int.bitWidth - (n - 1).leadingZeroBitCount)
  }
  static func fft(_ x: inout [FFTValue], inverse: Bool = false) {
    let n = x.count
    guard n > 1 else { return }
    precondition(n.nonzeroBitCount == 1)
    var j = 0
    for i in 1..<n {
      var bit = n >> 1
      while j & bit != 0 {
        j ^= bit
        bit >>= 1
      }
      j ^= bit
      if i < j { x.swapAt(i, j) }
    }
    var length = 2
    while length <= n {
      let half = length / 2
      let angle = (inverse ? 2.0 : -2.0) * Double.pi / Double(length)
      let root = FFTValue(cos(angle), sin(angle))
      for start in stride(from: 0, to: n, by: length) {
        var w = FFTValue(1)
        for k in start..<(start + half) {
          let a = x[k]
          let b = x[k + half] * w
          x[k] = a + b
          x[k + half] = a - b
          w = w * root
        }
      }
      length <<= 1
    }
    if inverse {
      let scale = 1 / Double(n)
      for k in x.indices {
        x[k].r *= scale
        x[k].i *= scale
      }
    }
  }
  static func spectrum(_ signal: [Double], n: Int) -> [FFTValue] {
    var x = [FFTValue](repeating: FFTValue(), count: n)
    for k in 0..<min(signal.count, n) { x[k].r = signal[k] }
    fft(&x)
    return x
  }
  public static func convolve(_ a: [Double], _ b: [Double]) -> [Double] {
    guard !a.isEmpty, !b.isEmpty else { return [] }
    let length = a.count + b.count - 1
    let n = powerOfTwo(length)
    var left = spectrum(a, n: n)
    let right = spectrum(b, n: n)
    for i in left.indices { left[i] = left[i] * right[i] }
    fft(&left, inverse: true)
    return left.prefix(length).map(\.r)
  }
  public static func minPhase(_ db: [Double], taps: Int = 16_384, compute: String = "cpu") throws
    -> [Double]
  {
    let n = fftSize
    guard db.count == n / 2 + 1, db.allSatisfy(\.isFinite), (1...n).contains(taps),
      ["auto", "cpu", "cuda"].contains(compute)
    else { throw DSPError("Invalid minimum-phase design input") }
    let driver: CUDAFFT?
    if compute == "cuda" {
      driver = try CUDAFFT(size: n)
    } else if compute == "auto" {
      driver = try? CUDAFFT(size: n)
    } else {
      driver = nil
    }
    func transform(_ x: inout [FFTValue], inverse: Bool = false) throws {
      if let driver {
        try driver.transform(&x, inverse: inverse)
      } else {
        fft(&x, inverse: inverse)
      }
    }
    do {
      var x = (0..<n).map { FFTValue(min(30, max(-60, db[min($0, n - $0)])) * log(10) / 20) }
      try transform(&x, inverse: true)
      for k in 0..<n {
        if k > n / 2 {
          x[k] = FFTValue()
        } else {
          x[k] = FFTValue(x[k].r * ((k == 0 || k == n / 2) ? 1 : 2))
        }
      }
      try transform(&x)
      for k in x.indices {
        let value = x[k]
        let gain = exp(value.r)
        x[k] = FFTValue(gain * cos(value.i), gain * sin(value.i))
      }
      try transform(&x, inverse: true)
      var h = x.prefix(taps).map(\.r)
      let m = taps / 16
      for k in 0..<m { h[taps - m + k] *= 0.5 + 0.5 * cos(.pi * Double(k) / Double(m)) }
      return h
    } catch {
      if compute == "auto", driver != nil { return try minPhase(db, taps: taps, compute: "cpu") }
      throw error
    }
  }
  public static func magnitudeDB(_ samples: [Double], rate: Int = 48_000) -> [Double] {
    let n = powerOfTwo(max(fftSize, samples.count))
    let x = spectrum(samples, n: n).prefix(n / 2 + 1).map { 20 * log10(max($0.magnitude, 1e-9)) }
    return frequencies.map { sample(x, at: $0 * Double(n) / Double(rate)) }
  }
  static func sample(_ a: [Double], at x: Double) -> Double {
    let index = min(max(0, x), Double(a.count - 1))
    let i = Int(index)
    return a[i] + (a[min(i + 1, a.count - 1)] - a[i]) * (index - Double(i))
  }
  public static func interpolate(_ x: [Double], _ y: [Double], at positions: [Double]) -> [Double] {
    precondition(x.count == y.count && !x.isEmpty)
    return positions.map { p in
      if p <= x[0] { return y[0] }
      if p >= x[x.count - 1] { return y[y.count - 1] }
      var lo = 0
      var hi = x.count - 1
      while hi - lo > 1 {
        let mid = (lo + hi) / 2
        if x[mid] <= p { lo = mid } else { hi = mid }
      }
      return y[lo] + (y[hi] - y[lo]) * (p - x[lo]) / (x[hi] - x[lo])
    }
  }
  public static func logWindow(_ loA: Double, _ loB: Double, _ hiA: Double, _ hiB: Double)
    -> [Double]
  {
    frequencies.map {
      let f = log(max(1, $0))
      let up = min(1, max(0, (f - log(loA)) / log(loB / loA)))
      let down = min(1, max(0, (log(hiB) - f) / log(hiB / hiA)))
      return 0.25 * (1 - cos(.pi * up)) * (1 - cos(.pi * down))
    }
  }
  public static func tame(_ db: [Double]) -> [Double] {
    precondition(db.count == frequencies.count)
    var sums = [0.0]
    for d in db { sums.append(sums.last! + pow(10, d / 10)) }
    func smoothed(_ k: Int, _ fraction: Double) -> Double {
      let width = pow(2, 0.5 / fraction)
      let lo = min(k, Int(ceil(Double(k) / width)))
      let hi = min(db.count, max(k + 1, Int(floor(Double(k) * width)) + 1))
      return 10 * log10(max(0, (sums[hi] - sums[lo]) / Double(hi - lo)) + 1e-30)
    }
    return db.indices.map { i in
      let f = max(1, frequencies[i])
      let w6 = min(1, max(0, log(f / 1500) / log(2500 / 1500.0)))
      let w3 = min(1, max(0, log(f / 5000) / log(7000 / 5000.0)))
      return min(6, (1 - w6) * db[i] + w6 * ((1 - w3) * smoothed(i, 6) + w3 * smoothed(i, 3)))
    }
  }
  static func geom(_ low: Double, _ high: Double, _ count: Int) -> [Double] {
    (0..<count).map { low * exp(log(high / low) * Double($0) / Double(count - 1)) }
  }
  static func median(_ values: [Double]) -> Double {
    let a = values.sorted()
    let n = a.count
    return (a[(n - 1) / 2] + a[n / 2]) * 0.5
  }
  static func rounded(_ x: Double, _ digits: Int) -> Double {
    let scale = pow(10, Double(digits))
    return (x * scale).rounded(.toNearestOrEven) / scale
  }
}

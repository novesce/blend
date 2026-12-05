// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum Timing {
  static let bands = [20.0, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250]
  struct Fourier {
    let size: Int
    let mode: String
    let driver: CUDAFFT?
    init(_ n: Int, _ backend: String) throws {
      size = n
      mode = backend
      if backend == "cuda" {
        driver = try CUDAFFT(size: n)
      } else if backend == "auto" {
        driver = try? CUDAFFT(size: n)
      } else {
        driver = nil
      }
    }
    func transform(_ x: inout [FFTValue], inverse: Bool = false) throws {
      if let driver {
        do {
          try driver.transform(&x, inverse: inverse)
          return
        } catch { if mode == "cuda" { throw error } }
      }
      DSP.fft(&x, inverse: inverse)
    }
    func spectrum(_ x: [Double]) throws -> [FFTValue] {
      var result = Array(repeating: FFTValue(), count: size)
      for i in 0..<min(x.count, size) { result[i].r = x[i] }
      try transform(&result)
      return result
    }
  }

  /// A forward/reverse third-order Butterworth bandpass followed by a Hilbert
  /// envelope. Evaluate the digital filter at its bilinear-warped frequencies.
  static func lag(_ matrix: Matrix, _ backend: String) throws -> [Double] {
    let n = DSP.powerOfTwo(matrix[0].count + 28800)
    let fft = try Fourier(n, backend)
    let ears = try (0..<2).map {
      try fft.spectrum(Array(repeating: 0, count: 4800) + add(matrix[$0], matrix[$0 + 2]))
    }
    let warped = (0...n / 2).map { tan(.pi * Double($0) / Double(n)) }
    let ranges = [(1000.0, 4000.0)] + bands.map { ($0 / sqrt(2), $0 * sqrt(2)) }
    var peaks = [Int]()
    for (lo, hi) in ranges {
      let low = tan(.pi * lo / 48000)
      let high = tan(.pi * hi / 48000)
      let weights = warped.map { u -> FFTValue in
        if u == 0 { return FFTValue() }
        let v = (u * u - low * high) / ((high - low) * u)
        let v2 = v * v
        return FFTValue(2 / (1 + v2 * v2 * v2))
      }
      var power = Array(repeating: 0.0, count: n)
      for s in ears {
        var analytic = [FFTValue](repeating: FFTValue(), count: n)
        for j in 1..<n / 2 { analytic[j] = s[j] * weights[j] }
        try fft.transform(&analytic, inverse: true)
        for j in 0..<n { power[j] += analytic[j].power }
      }
      peaks.append(power.indices.max(by: { power[$0] < power[$1] }) ?? 0)
    }
    return peaks.dropFirst().map { Double($0 - peaks[0]) / 48 }
  }

  static func correction(_ positivePhase: [Double], _ fft: Fourier) throws -> [Double] {
    var complex = (0..<fft.size).map { i -> FFTValue in
      let p = i <= fft.size / 2 ? positivePhase[i] : -positivePhase[fft.size - i]
      return FFTValue(cos(p), sin(p))
    }
    try fft.transform(&complex, inverse: true)
    return complex.map(\.r)
  }

  static func align(
    _ base: Matrix, backend: String, strict: Bool, laptop: Bool = false, portable: Bool = false
  ) throws
    -> Matrix
  {
    let f = DSP.frequencies
    let fft = try Fourier(DSP.fftSize, backend)
    let logs = f.map { log(max(1, $0)) }
    var tau = bands.map { _ in 0.0 }
    var aligned = base
    let bandIndices = bands.indices.filter {
      bands[$0] >= (laptop ? 100 : 31.5) && bands[$0] <= 125
    }
    func error(_ lag: [Double]) -> Double { bandIndices.map { abs(lag[$0]) }.max() ?? 0 }
    for attempt in 0..<3 {
      let lag = try lag(aligned, backend)
      if attempt > 0 && error(lag) < 0.4 { break }
      tau = bands.indices.map { clamp(tau[$0] + lag[$0], 0, bands[$0] < 31.5 ? 10 : 12) }
      if tau.allSatisfy({ $0 == 0 }) { break }
      var group = DSP.interpolate(bands.map(log), tau, at: logs)
      for i in group.indices {
        let w = clamp((log(250) - logs[i]) / log(250 / 150.0), 0, 1)
        group[i] *= 0.5 - 0.5 * cos(.pi * w)
      }
      let delay = ceil(group.max() ?? 0) + 8
      var phase = flat()
      for i in 1..<phase.count {
        phase[i] = phase[i - 1] + Double.pi / 1000 * (group[i] + group[i - 1]) * f[1]
      }
      let end = phase.last!
      let remainder = (end / (2 * .pi)).rounded(.toNearestOrEven) * 2 * .pi - end
      for i in phase.indices {
        let fade = 0.5 - 0.5 * cos(.pi * clamp((f[i] - 200) / 500, 0, 1))
        phase[i] += remainder * fade - 2 * .pi * f[i] * delay / 1000
      }
      var h = Array(try correction(phase, fft).prefix(Int((delay + 300) * 48)))
      let m = 2400
      for i in 0..<m { h[h.count - m + i] *= 0.5 + 0.5 * cos(.pi * Double(i) / Double(m)) }
      aligned = base.map { DSP.convolve($0, h) }
    }
    guard strict else { return aligned }
    let tolerance = portable ? 0.4 : 0.5
    if try error(lag(aligned, backend)) < tolerance && magnitudeError(aligned, base) < 0.3 {
      return aligned
    }
    // Highly resonant custom devices can require a longer finite all-pass.
    let center = try fft.spectrum(add(base[0], base[3]))
    var unwrapped = flat()
    var shift = 0.0
    var previous = 0.0
    for i in unwrapped.indices {
      let phase = atan2(center[i].i, center[i].r)
      if phase - previous > .pi { shift -= 2 * .pi }
      if previous - phase > .pi { shift += 2 * .pi }
      unwrapped[i] = phase + shift
      previous = phase
    }
    let spectra = try base.map(fft.spectrum)
    for delay in [16, 24, 32, 48, 96] {
      let offset = delay * 48
      let phase = f.indices.map { i in
        let low = 0.5 + 0.5 * cos(.pi * clamp(log2(max(1, f[i]) / 180) / 1.8, 0, 1))
        return -low * unwrapped[i] - 2 * .pi * f[i] * Double(offset) / 48000
      }
      let transfer = (0..<fft.size).map { i -> FFTValue in
        let p = i <= fft.size / 2 ? phase[i] : -phase[fft.size - i]
        return FFTValue(cos(p), sin(p))
      }
      aligned = try spectra.map { path in
        var s = zip(path, transfer).map(*)
        try fft.transform(&s, inverse: true)
        var h = s.prefix(offset + base[0].count).map(\.r)
        for i in 0..<96 {
          let w = 0.5 - 0.5 * cos(.pi * Double(i) / 95)
          h[i] *= w
          h[h.count - 1 - i] *= w
        }
        return h
      }
      if try error(lag(aligned, backend)) < tolerance && magnitudeError(aligned, base) < 0.3 {
        return aligned
      }
    }
    throw DesignError(
      "The custom response exceeds Tight Kick's 0.5 ms timing or 0.3 dB magnitude limit.")
  }

  static func magnitudeError(_ a: Matrix, _ b: Matrix) -> Double {
    var error = 0.0
    let size = DSP.powerOfTwo(max(262144, 4 * b[0].count))
    let lower = Int(ceil(Double(size) * 20 / 48000))
    let upper = Int(Double(size) * 20000 / 48000)
    for i in 0..<4 {
      if !b[i].contains(where: { $0 != 0 }) && !a[i].contains(where: { $0 != 0 }) { continue }
      let before = DSP.spectrum(b[i], n: size)
      let after = DSP.spectrum(a[i], n: size)
      for j in lower...upper {
        error = max(
          error, abs(20 * log10(max(after[j].magnitude, 1e-12) / max(before[j].magnitude, 1e-12))))
      }
    }
    return error
  }
}

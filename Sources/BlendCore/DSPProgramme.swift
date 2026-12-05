// SPDX-License-Identifier: GPL-3.0-only
import Foundation

// PCG XSL-RR 128/64 and 256 equal-area Gaussian layers reproduce the random
// sequences used for the original three calibration recordings. Derive layer
// boundaries from the density so no distribution tables need to be shipped.
struct ProgrammeNoise {
  private var state: UInt128
  private let increment: UInt128
  private let multiplier: UInt128 = 47_026_247_687_942_121_848_144_207_491_837_523_525
  private static let tail = 3.6541528853610088
  private static func density(_ x: Double) -> Double { exp(-x * x / 2) }
  private static let widths: [Double] = {
    let r = tail
    let volume = r * density(r) + sqrt(Double.pi / 2) * erfc(r / sqrt(2))
    var x = [Double](repeating: 0, count: 256)
    x[0] = volume / density(r)
    x[255] = r
    for i in stride(from: 254, through: 1, by: -1) {
      x[i] = sqrt(-2 * log(volume / x[i + 1] + density(x[i + 1])))
    }
    return x
  }()
  init(seed: Int) {
    switch seed {
    case 1:
      state = 207_833_532_711_051_698_738_587_646_355_624_148_094
      increment = 194_290_289_479_364_712_180_083_596_243_593_368_443
    case 5:
      state = 304_397_142_111_423_816_445_458_517_940_380_168_174
      increment = 233_193_750_087_604_940_414_945_475_171_846_202_189
    default:
      state = 61_443_347_815_480_377_486_656_218_041_937_673_925
      increment = 317_612_346_296_202_158_696_945_144_441_957_901_887
    }
  }
  mutating func word() -> UInt64 {
    state = state &* multiplier &+ increment
    let x = UInt64(truncatingIfNeeded: state) ^ UInt64(state >> 64)
    let r = Int(state >> 122)
    return x >> r | x << ((64 - r) & 63)
  }
  mutating func uniform() -> Double { Double(word() >> 11) * 0x1p-53 }
  mutating func normal() -> Double {
    while true {
      let w = word()
      let layer = Int(w & 255)
      let mantissa = (w >> 9) & 0x000f_ffff_ffff_ffff
      let x = Double(mantissa) * 0x1p-52 * Self.widths[layer]
      let sign: Double = (w & 256 == 0 ? 1 : -1)
      let inner = layer == 0 ? Self.tail : (layer == 1 ? 0 : Self.widths[layer - 1])
      if x < inner { return sign * x }
      if layer == 0 {
        while true {
          let distance = -log1p(-uniform()) / Self.tail
          let energy = -log1p(-uniform())
          if 2 * energy > distance * distance {
            return (mantissa & 256 == 0 ? 1 : -1) * (Self.tail + distance)
          }
        }
      }
      let bottom = Self.density(Self.widths[layer])
      let top = Self.density(inner)
      if bottom + (top - bottom) * uniform() < Self.density(x) { return sign * x }
    }
  }
}

extension LevelCalibration {
  static func master(_ input: Stereo, target: Double?) -> Stereo {
    func normalized(_ x: Stereo) -> Stereo {
      let peak = x.reduce(0.0) { max($0, $1.reduce(0.0) { max($0, abs($1)) }) }
      return amplified(x, amplitude(-0.1) / peak)
    }
    var x = normalized(input)
    if let target {
      for _ in 0..<80 {
        if loudness(x) >= target { break }
        let gain = amplitude(0.5)
        let g = limit(peaks(x), gain: gain, threshold: -0.1, look: 2, release: 60)
        x = normalized(limited(x, g, gain: gain))
      }
    }
    return x
  }
  private static func voiced(_ source: [Double], bands: [(Double, Double)]) -> [Double] {
    var result = [Double](repeating: 0, count: source.count)
    for (f, w) in bands {
      let formant = bandpass(source, f - w, f + w)
      for i in source.indices { result[i] += formant[i] }
    }
    return result
  }
  static func pop() -> Stereo {
    var random = ProgrammeNoise(seed: 1)
    let beat = fs / 2
    let n = fs * 8
    let tau = 2 * Double.pi
    var x = [[Double]](repeating: [Double](repeating: 0, count: n), count: 2)
    for start in stride(from: 0, to: n - beat, by: beat) {
      for j in 0..<beat {
        let t = Double(j) / Double(fs)
        let hit = 0.9 * sin(tau * (50 + 90 * exp(-t * 35)) * t) * exp(-t * 9)
        x[0][start + j] += hit
        x[1][start + j] += hit
      }
      if (start / beat) % 2 == 1 {
        for j in 0..<beat {
          let t = Double(j) / Double(fs)
          let snare = random.normal() * exp(-t * 25) * 0.5 + sin(tau * 190 * t) * exp(-t * 30) * 0.4
          x[0][start + j] += snare
          x[1][start + j] += 0.9 * snare
        }
      }
      for h in 0..<4 {
        let hat = cutoff(
          (0..<beat / 4).map { random.normal() * exp(-Double($0) / Double(fs) * 60) * 0.15 }, 7000,
          high: true)
        for j in hat.indices {
          x[0][start + h * beat / 4 + j] += hat[j] * 0.8
          x[1][start + h * beat / 4 + j] += hat[j]
        }
      }
    }
    var phase = 0.0
    let low = (0..<n).map { i -> Double in
      phase += 55 * pow(2, Double(i / (2 * fs) % 4) * 5 / 12)
      return sin(tau * phase / Double(fs)) >= 0 ? 0.35 : -0.35
    }
    // A fourth-order Butterworth lowpass equals the cascade of its two quadratic factors.
    let bass = cutoff(
      cutoff(low, 300, q: 1 / (2 * cos(.pi / 8))), 300, q: 1 / (2 * cos(3 * .pi / 8)))
    for ear in 0..<2 { for i in bass.indices { x[ear][i] += bass[i] } }
    for f in [220.0, 277, 330, 440] {
      let p = [random.uniform() * 6.28, random.uniform() * 6.28]
      for i in 0..<n {
        let t = Double(i) / Double(fs)
        x[0][i] += 0.06 * sin(tau * f * t + p[0]) * (1 + 0.3 * sin(tau * 0.3 * t))
        x[1][i] += 0.06 * sin(tau * f * 1.003 * t + p[1]) * (1 + 0.3 * sin(tau * 0.27 * t))
      }
    }
    phase = 0
    let voice = voiced(
      (0..<n).map { i -> Double in
        phase += 200 * (1 + 0.1 * sin(tau * 3 * Double(i) / Double(fs)))
        return sin(tau * phase / Double(fs)) >= 0 ? 1 : -1
      }, bands: [(700, 100), (1200, 150), (2600, 300)])
    for i in 0..<n where sin(tau * 1.5 * Double(i) / Double(fs)) > -0.2 {
      x[0][i] += 0.25 * voice[i]
      x[1][i] += 0.25 * voice[i]
    }
    return x
  }
  static func edm() -> Stereo {
    let beat = fs / 2
    let n = 8 * fs
    let tau = 2 * Double.pi
    var random = ProgrammeNoise(seed: 5)
    var common = [Double](repeating: 0, count: n)
    var envelope = [Double](repeating: 1, count: n)
    var lead = common
    var hat = common
    for start in stride(from: 0, to: n - beat, by: beat) {
      for j in 0..<beat {
        let t = Double(j) / Double(fs)
        common[start + j] = 0.8 * sin(tau * (45 + 110 * exp(-t * 40)) * t) * exp(-t * 7)
        envelope[start + j] = 1 - 0.7 * exp(-t * 12)
      }
    }
    for i in 0..<n {
      let t = Double(i) / Double(fs)
      common[i] += 0.5 * sin(tau * 45 * t) * envelope[i]
      for k in 1..<30 {
        let w = tau * Double(k) * t
        lead[i] += (sin(w * 328.5) + sin(w * 331.5)) / Double(k)
      }
      lead[i] *= 0.03
    }
    lead = cutoff(lead, 4000)
    for start in stride(from: beat / 2, to: n - beat, by: beat) {
      for j in 0..<2400 {
        hat[start + j] += random.normal() * exp(-Double(j) / Double(fs) * 80) * 0.2
      }
    }
    hat = cutoff(hat, 8000, high: true)
    return (0..<2).map { ear in
      (0..<n).map { i in
        common[i] + lead[i] * envelope[i] * (ear == 0 ? 1 : 0.95) + hat[i] * (ear == 0 ? 0.9 : 1)
      }
    }
  }
  static func film() -> Stereo {
    let n = 8 * fs
    let tau = 2 * Double.pi
    var random = ProgrammeNoise(seed: 13)
    var phase = 0.0
    var voice = voiced(
      (0..<n).map { i -> Double in
        phase += 140 * (1 + 0.15 * sin(tau * 2.3 * Double(i) / Double(fs)))
        return sin(tau * phase / Double(fs)) >= 0 ? 1 : -1
      }, bands: [(500, 80), (1500, 200), (2500, 300)])
    for i in 0..<n {
      let t = Double(i) / Double(fs)
      if sin(tau * 2.7 * t) <= 0 || sin(tau * 0.4 * t) <= -0.6 { voice[i] = 0 }
    }
    let scale = amplitude(-27 - loudness([voice, voice]))
    voice = voice.map { $0 * scale }
    let boom = cutoff(
      (0..<Int(1.2 * Double(fs))).map { j -> Double in
        let t = Double(j) / Double(fs)
        return random.normal() * exp(-t * 5) + 2 * sin(tau * (35 + 60 * exp(-t * 10)) * t)
          * exp(-t * 3)
      }, 25, high: true)
    let level = 0.95 / boom.reduce(0.0) { max($0, abs($1)) }
    for i in boom.indices { voice[3 * fs + i] += boom[i] * level }
    return [voice, voice]
  }
  static let programmes: [Stereo] = {
    let raw = pop()
    let hottest = master(raw, target: -7)
    return [
      hottest, master(raw, target: -9), master(raw, target: -12),
      amplified(hottest, amplitude(-14 - loudness(hottest))), master(raw, target: nil),
      master(edm(), target: -7.5), film(),
    ]
  }()
}

// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension BlendDSP {
  /// Read little-endian RIFF PCM (including packed 24-bit) or IEEE float. Channels are planar.
  public static func readWAV(_ url: URL) throws -> (rate: Int, channels: [[Double]]) {
    let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
    func invalid(_ reason: String) -> DSPError { DSPError("\(url.lastPathComponent): \(reason)") }
    func word(_ offset: Int, _ count: Int) -> UInt64 {
      var value: UInt64 = 0
      for i in 0..<count { value |= UInt64(bytes[offset + i]) << (8 * i) }
      return value
    }
    func tag(_ n: Int) -> String { String(decoding: bytes[n..<n + 4], as: UTF8.self) }
    guard bytes.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else {
      throw invalid("expected a RIFF/WAVE file")
    }
    let end = 8 + Int(word(4, 4))
    guard end >= 12, end <= bytes.count else { throw invalid("truncated RIFF/WAVE file") }
    var offset = 12
    var format = 0
    var bits = 0
    var count = 0
    var rate = 0
    var frameSize = 0
    var block: Range<Int>?
    while offset + 8 <= end {
      let start = offset + 8
      let size = Int(word(offset + 4, 4))
      guard size <= end - start else { throw invalid("truncated WAVE chunk") }
      switch tag(offset) {
      case "fmt ":
        guard size >= 16 else { throw invalid("incomplete format information") }
        format = Int(word(start, 2))
        count = Int(word(start + 2, 2))
        rate = Int(word(start + 4, 4))
        frameSize = Int(word(start + 12, 2))
        bits = Int(word(start + 14, 2))
        if format == 0xfffe {
          guard size >= 40 else { throw invalid("invalid extensible format") }
          format = Int(word(start + 24, 4))
        }
      case "data": block = start..<start + size
      default: break
      }
      offset = start + size + (size % 2)
    }
    guard
      (format == 1 && [8, 16, 24, 32].contains(bits)) || (format == 3 && [32, 64].contains(bits)),
      rate > 0, count > 0, count <= 64, frameSize == count * (bits / 8),
      let block, !block.isEmpty, block.count % frameSize == 0
    else { throw invalid("unsupported or invalid sample format") }
    let frames = block.count / frameSize
    let width = bits / 8
    let scale = exp2(Double(bits - 1))
    var channels = [[Double]]()
    var audible = false
    for ch in 0..<count {
      var channel = [Double]()
      channel.reserveCapacity(frames)
      for frame in 0..<frames {
        let raw = word(block.lowerBound + frame * frameSize + ch * width, width)
        let value: Double
        if format == 3 {
          value = bits == 32 ? Double(Float(bitPattern: UInt32(raw))) : Double(bitPattern: raw)
        } else if bits == 8 {
          value = Double(raw) / 128 - 1
        } else {
          let shift = 64 - bits
          value = Double(Int64(bitPattern: raw << shift) >> shift) / scale
        }
        guard value.isFinite else { throw invalid("non-finite impulse response") }
        audible = audible || value != 0
        channel.append(value)
      }
      channels.append(channel)
    }
    guard audible else { throw invalid("silent impulse response") }
    return (rate, channels)
  }
  static func besselI0(_ x: Double) -> Double {
    var sum = 1.0
    var term = 1.0
    for k in 1...50 {
      term *= pow(x / (2 * Double(k)), 2)
      sum += term
      if term < 1e-15 * sum { break }
    }
    return sum
  }
  private static func resample(_ x: [Double], from: Int, to: Int, guardSamples: Int?) -> [Double] {
    guard !x.isEmpty, from > 0, to > 0 else { return [] }
    if from == to { return [Double](repeating: 0, count: guardSamples ?? 0) + x }
    var gcd = from
    var divisor = to
    while divisor != 0 { (gcd, divisor) = (divisor, gcd % divisor) }
    let up = to / gcd
    let down = from / gcd
    let factor = max(up, down)
    let half = guardSamples.map { $0 * down } ?? (64 * factor)
    let scale = besselI0(10)
    let cutoff = 1 / Double(factor)
    var filter = (-half...half).map { k in
      let kt = Double(k)
      let t = kt / Double(half)
      let a = .pi * cutoff * kt
      return cutoff * (k == 0 ? 1 : sin(a) / a) * besselI0(10 * sqrt(max(0, 1 - t * t))) / scale
    }
    let total = filter.reduce(0, +)
    for k in filter.indices { filter[k] *= Double(down) / total }
    let length =
      guardSamples == nil
      ? (x.count * up + down - 1) / down : ((x.count - 1) * up + 2 * half) / down + 1
    return (0..<length).map { k in
      let center = k * down + (guardSamples == nil ? half : 0)
      let lo = max(0, (center - 2 * half + up - 1) / up)
      let hi = min(x.count - 1, center / up)
      if hi < lo { return 0 }
      var sum = 0.0
      for i in lo...hi { sum += x[i] * filter[center - i * up] }
      return sum
    }
  }
  public static func to48(_ samples: [Double], from: Int) -> [Double] {
    resample(samples, from: from, to: rate, guardSamples: rate / 500)
  }
  public static func resampleIR(_ samples: [Double], from: Int, to: Int) -> [Double] {
    resample(samples, from: from, to: to, guardSamples: nil)
  }
}

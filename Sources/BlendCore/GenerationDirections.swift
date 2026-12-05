// SPDX-License-Identifier: GPL-3.0-only
import Foundation

private func lowpass(_ hz: Double, _ taps: Int) -> [Double] {
  let mid = taps / 2
  let norm = DSP.besselI0(10)
  let h = (0..<taps).map { i -> Double in
    let k = Double(i - mid)
    let ratio = k / Double(mid)
    let cut = 2 * hz / 48000
    let sinc = k == 0 ? cut : sin(.pi * cut * k) / (.pi * k)
    return sinc * DSP.besselI0(10 * sqrt(max(0, 1 - ratio * ratio))) / norm
  }
  return scale(h, 1 / h.reduce(0, +))
}
private func highpass(_ hz: Double, _ taps: Int) -> [Double] {
  var h = scale(lowpass(hz, taps), -1)
  h[taps / 2] += 1
  let nyquist = h.indices.reduce(0.0) { $0 + (($1 - taps / 2).isMultiple(of: 2) ? h[$1] : -h[$1]) }
  return scale(h, 1 / nyquist)
}
private func allpass(_ delays: [Int]) -> [Double] {
  var x = padded([1], 1024)
  for d in delays {
    var y = [Double](repeating: 0, count: x.count)
    for i in x.indices {
      y[i] = -0.4 * x[i]
      if i >= d { y[i] += x[i - d] + 0.4 * y[i - d] }
    }
    x = y
  }
  for i in 0..<128 { x[896 + i] *= cosineFall(Double(i) / 127) }
  return x
}
func hybridBass(_ k: Matrix) -> Matrix {
  let taps = 1537
  let lp = lowpass(315, taps)
  let overlap = subtract(lowpass(405, taps), lowpass(230, taps))
  let c = DSP.convolve(scale(add(k[0], k[3]), 0.5), overlap)
  let index = (0..<k[0].count).max { c[$0 + taps / 2] < c[$1 + taps / 2] } ?? 0
  return (0..<4).map { p in
    var x = k[p]
    if p == 0 || p == 3 { x[index] -= 1 }
    var wet = DSP.convolve(x, lp)
    if p == 0 || p == 3 { wet[index + taps / 2] += 1 }
    return wet
  }
}

struct RoomMeasurements {
  let front: Matrix
  let rear: Matrix?
  let bed: [String: Matrix]
  let tags: [String]

  func fit(_ size: Double) throws -> RoomMeasurements {
    if abs(size - 1) < 0.0001 { return self }
    return try RoomMeasurements(
      front: fitEars(front, size), rear: rear.map { try fitEars($0, size) },
      bed: bed.mapValues { try fitEars($0, size) }, tags: tags)
  }
}

extension PresetDesign {
  func directions() throws -> RoomMeasurements {
    let all = Set(try ASH.index())
    let base = isAtmos ? "R32" : "R01"
    let room = (o["room"] ?? base).uppercased()
    let head = (o["head"] ?? "C1").uppercased()
    guard let angle = Int(o["angle"] ?? "30"), angle > 0 else {
      throw DesignError("--angle needs a positive integer.")
    }
    let prefix = "BRIRs/\(room)/BRIR_\(room)_\(head)_"
    func load(_ path: String) throws -> Matrix {
      guard all.contains(path) else {
        throw DesignError(
          "No ASH measurement for \(path). Use --list-rooms to see available heads.")
      }
      let wave = try measurement(path)
      return wave.channels.map { DSP.to48($0, from: wave.rate) }
    }
    func pair(_ candidates: [(Int, Int)]) throws -> Matrix? {
      for (elev, az) in candidates {
        let left = prefix + "E\(elev)_A\(-az).wav"
        let right = prefix + "E\(elev)_A\(az).wav"
        if all.contains(left) && all.contains(right) {
          let l = try load(left)
          let r = try load(right)
          guard l.count == 2, r.count == 2 else {
            throw DesignError("A directional measurement must have two ear channels.")
          }
          let channels = l + r
          let n = channels.map(\.count).max() ?? 0
          return channels.map { padded($0, n) }
        }
      }
      return nil
    }
    let front: Matrix
    if angle == 30 {
      front = try load(prefix + "True_Stereo.wav")
    } else if let measured = try pair([(0, angle)]) {
      front = measured
    } else {
      throw DesignError("No measured ±\(angle)° pair for \(room)/\(head).")
    }
    guard front.count == 4 else {
      throw DesignError("Expected four channels in the front room measurement.")
    }
    var rear: Matrix?
    var bed = [String: Matrix]()
    if o.number("surround", 0) > 0 || (o.has("surround") && o["surround"] == nil) {
      rear = try pair([135, 120, 150, 110, 90].map { (0, $0) })
      if rear == nil { throw DesignError("No lateral or rear measurements for \(room)/\(head).") }
    }
    if isAtmos {
      let c = prefix + "E0_A0.wav"
      if all.contains(c) {
        let m = try load(c)
        guard m.count == 2 else { throw DesignError("Invalid center measurement.") }
        bed["center"] = m
      }
      bed["side"] = try pair([105, 90, 110, 120].map { (0, $0) })
      bed["rear"] = try pair([135, 150, 120].map { (0, $0) })
      bed["top_front"] = try pair([(45, 45), (45, 30), (30, 45), (30, 30)])
      bed["top_rear"] = try pair([(45, 135), (30, 135), (45, 120), (30, 120)])
      let lift = try DSP.minPhase(elevation(), taps: 4096)
      func elevated(_ p: Matrix) -> Matrix {
        p.map { Array(DSP.convolve($0, lift).prefix($0.count)) }
      }
      if bed["top_front"] == nil { bed["top_front"] = try pair([(0, 45), (0, 30)]).map(elevated) }
      if bed["top_rear"] == nil { bed["top_rear"] = bed["rear"].map(elevated) }
      guard bed.keys.contains(where: { $0 != "center" }) else {
        throw DesignError("No surround or overhead measurements in \(room)/\(head).")
      }
    }
    let tags = [
      room == base ? "" : room, head == "C1" ? "" : head, angle == 30 ? "" : "\(angle)deg",
    ].filter { !$0.isEmpty }
    return RoomMeasurements(front: front, rear: rear, bed: bed, tags: tags)
  }

  func atmosArray(_ k: Matrix, _ bed: [String: Matrix], _ amount: Double, _ space: Double) throws
    -> Matrix
  {
    let reference = bandRMS(sidePaths(k), 700, 8000)
    guard reference > 1e-12, amount > 0 else { return k }
    let stages: [(String, Double, Double, Double, Double, Double, Double, [Int], [Int])] = [
      ("side", 220, 5, 40, 80, 0.44, 0, [19, 41, 73], [23, 47, 79]),
      ("rear", 260, 10, 50, 95, 0.34, -2, [37, 61, 97], [41, 67, 101]),
      ("top_front", 450, 7.5, 45, 85, 0.4, 0, [29, 53, 83], [31, 59, 89]),
      ("top_rear", 550, 12.5, 55, 100, 0.3, -1.5, [43, 71, 103], [47, 73, 107]),
    ]
    var result = k
    let arrival = onset(k)
    for (key, hz, delay, f0, f1, gain, shelf, la, ra) in stages {
      guard let p = bed[key] else { continue }
      let t0 = onset(p)
      let start = max(0, t0 - 48)
      let end = min(p[0].count, t0 + Int((space <= 0 ? 4 : f1) * 48))
      let win = (start..<end).map { index -> Double in
        let ms = Double(index - t0) / 48
        let d = cosineFall(ms - 2)
        return d + min(space, 1.5) * (1 - d) * cosineFall((ms - f0) / (f1 - f0))
      }
      let cropped = p.map { times(Array($0[start..<end]), win) }
      let l = allpass(la)
      let r = allpass(ra)
      var high = highpass(hz, 1025)
      if shelf != 0 {
        high = DSP.convolve(high, try DSP.minPhase(db("HS", 8000, shelf, 0.7), taps: 1024))
      }
      let pair = (0..<2).map {
        DSP.convolve(subtract(DSP.convolve(cropped[$0], l), DSP.convolve(cropped[$0 + 2], r)), high)
      }
      let measured = bandRMS(pair, 700, 8000)
      guard measured > 1e-12 else { continue }
      let offset = arrival + Int((delay * 48).rounded()) - (t0 - start) - 512
      let n = max(result[0].count, offset + pair[0].count)
      result = result.map { padded($0, n) }
      let level = 0.5 * amount * gain * reference / measured
      for ear in 0..<2 {
        for i in max(0, -offset)..<pair[ear].count {
          let d = level * pair[ear][i]
          result[ear][i + offset] += d
          result[ear + 2][i + offset] -= d
        }
      }
    }
    return result
  }

  func surround(_ k: Matrix, _ rear: Matrix, _ device: Matrix, amount: Double) throws -> Matrix {
    guard amount > 0 else { return k }
    let arrival = onset(rear)
    let start = max(0, arrival - 48)
    let end = min(rear[0].count, arrival + 3120)
    let high = highpass(500, 1025)
    let response = try sidePaths(rear).enumerated().map { ear, x in
      let cropped = (start..<end).map {
        x[$0] * cosineFall((Double($0 - arrival) / 48000 - 0.025) / 0.040)
      }
      let equalized = try DSP.convolve(cropped, DSP.minPhase(device[ear]))
      return DSP.convolve(equalized, high)
    }
    let measured = bandRMS(response, 700, 8000)
    let ref = bandRMS(sidePaths(k), 700, 8000)
    guard measured > 1e-12, ref > 1e-12 else { return k }
    let offset = max(0, onset(k) - (arrival - start))
    let lead = [Double](repeating: 0, count: offset)
    let reflection = response.map { lead + scale($0, 0.5 * amount * ref / measured) }
    let size = DSP.powerOfTwo(max(65536, 2 * max(k[0].count, reflection[0].count)))
    let front = k.map { DSP.spectrum($0, n: size) }
    let peak = (0...size / 2).reduce(0.0) { prev, j in
      max(
        prev, front[0][j].magnitude + front[2][j].magnitude,
        front[1][j].magnitude + front[3][j].magnitude)
    }
    let trim = floor(10 * (-1 - max(0, 20 * log10(max(peak, 1e-12))) + push)) / 10
    let ceiling = pow(10, (-1 - trim + push) / 20)
    func allowance(_ response: Matrix) -> [Double] {
      var allowed = [Double](repeating: 1, count: size / 2 + 1)
      for ear in 0..<2 {
        let h = DSP.spectrum(response[ear], n: size)
        for j in allowed.indices {
          let l = front[ear][j]
          let r = front[ear + 2][j]
          let dry = l.magnitude + r.magnitude
          let wet = (l + h[j]).magnitude + (r - h[j]).magnitude
          if wet > ceiling && wet > dry {
            allowed[j] = min(allowed[j], clamp((ceiling - dry) / (wet - dry), 0, 1))
          }
        }
      }
      return allowed
    }
    var shaped = reflection
    let limits = allowance(reflection)
    if limits.min()! < 1 {
      let points = [0.0] + (0..<27).map { 250 * pow(2, Double($0) / 4) } + [24000]
      let levels = points.indices.map { i -> Double in
        let a = Int(ceil(points[max(0, i - 1)] * Double(size) / 48000))
        let b = Int(points[min(points.count - 1, i + 1)] * Double(size) / 48000)
        return limits[a...b].min() ?? 1
      }
      let n = 1024
      let gain = DSP.interpolate(
        points, levels, at: (0...n / 2).map { Double($0) * 48000 / Double(n) })
      var h = (0..<n).map { j -> FFTValue in
        let v = gain[min(j, n - j)]
        let p = -2 * .pi * Double(j * 256) / Double(n)
        return FFTValue(v * cos(p), v * sin(p))
      }
      DSP.fft(&h, inverse: true)
      let fir = (0..<513).map { h[$0].r * (0.5 - 0.5 * cos(2 * .pi * Double($0) / 512)) }
      shaped = reflection.map { Array(DSP.convolve($0, fir)[256..<(256 + $0.count)]) }
      let correction = allowance(shaped).min() ?? 1
      shaped = shaped.map { scale($0, correction) }
    }
    let n = max(k[0].count, shaped[0].count)
    return (0..<4).map { add(padded(k[$0], n), scale(padded(shaped[$0 % 2], n), $0 < 2 ? 1 : -1)) }
  }
}

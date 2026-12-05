// SPDX-License-Identifier: GPL-3.0-only
import Foundation

let octaveGrid = (0..<121).map { 20 * pow(2, Double($0) / 12) }
func logGrid(_ y: [Double], frequencies x: [Double] = octaveGrid) -> [Double] {
  DSP.interpolate(x.map(log), y, at: DSP.frequencies.map { log(max($0, 1)) })
}
func onset(_ paths: Matrix) -> Int {
  let peak = paths.reduce(0.0) { max($0, $1.lazy.map(abs).max() ?? 0) }
  return paths.compactMap { $0.firstIndex(where: { abs($0) > peak * 0.1 }) }.min() ?? 0
}
func cosineFall(_ x: Double) -> Double { 0.5 + 0.5 * cos(.pi * clamp(x, 0, 1)) }
func bandRMS(_ k: Matrix, _ lo: Double, _ hi: Double) -> Double {
  let n = 262144
  let a = Int(ceil(lo * Double(n) / 48000))
  let b = Int(hi * Double(n) / 48000)
  var sum = 0.0
  for path in k {
    let h = DSP.spectrum(path, n: n)
    for i in a...b { sum += h[i].power }
  }
  return sqrt(sum / Double((b - a + 1) * k.count))
}
func normalize(_ k: Matrix) -> Matrix {
  let n = k[0].count
  guard n > 0 else { return k }
  let window = min(120, n)
  var integral = [Double](repeating: 0, count: n + 1)
  for i in 0..<n { integral[i + 1] = integral[i] + k.reduce(0) { $0 + $1[i] * $1[i] } }
  func energy(_ i: Int) -> Double {
    integral[min(n, i + (window + 1) / 2)] - integral[max(0, i - window / 2)]
  }
  var peak = 0.0
  for i in 0..<n { peak = max(peak, energy(i)) }
  guard peak > 0 else { return k }
  var last = n - 1
  while last > 0 && energy(last) < peak * 1e-9 { last -= 1 }
  let end = min(n, last + 481)
  let fade = end - last - 1
  let result = k.map { source -> [Double] in
    var x = Array(source.prefix(end))
    if fade > 1 {
      for i in 0..<fade { x[last + 1 + i] *= cosineFall(Double(i) / Double(fade - 1)) }
    }
    return x
  }
  let level = bandRMS([add(result[0], result[2]), add(result[1], result[3])], 400, 1000)
  return level > 1e-12 ? result.map { scale($0, 1 / level) } : result
}

private func perceivedPower(_ paths: Matrix) -> [Double] {
  let n = paths[0].count
  let arrival = onset(paths)
  let start = max(arrival - 48, 0)
  let lead = arrival - start
  let lower = 0.003
  let upper = max(lower * 1.01, min(0.5, Double(n - arrival) / 48000))
  let time = DSP.geom(lower, upper, 16)
  var spectra = [[Double]]()
  for t in time {
    let duration = max(1, Int(ceil(t * 48000)))
    let length = min(lead + duration, n - start)
    let fade = max(1, Int(0.3 * Double(duration)))
    let window = (0..<length).map { cosineFall(Double($0 - lead - duration + fade) / Double(fade)) }
    var power = Array(repeating: 0.0, count: octaveGrid.count)
    for path in paths {
      let spec = DSP.spectrum((0..<length).map { path[start + $0] * window[$0] }, n: 131072)
      for i in octaveGrid.indices {
        let f = octaveGrid[i] * 131072 / 48000
        let j = Int(f)
        let alpha = f - Double(j)
        power[i] += (1 - alpha) * spec[j].power + alpha * spec[j + 1].power
      }
    }
    spectra.append(power.map { log(1e-30 + $0 / Double(paths.count)) })
  }
  let p = octaveGrid.indices.map { j in
    let want = clamp(8 / octaveGrid[j], lower, upper)
    let hi = time.firstIndex(where: { $0 >= want }) ?? 15
    let i = max(0, hi - 1)
    let alpha = log(want / time[i]) / log(time[i + 1] / time[i])
    return exp((1 - alpha) * spectra[i][j] + alpha * spectra[i + 1][j])
  }
  return octaveGrid.indices.map { j in
    let v = p[max(0, j - 2)...min(p.count - 1, j + 2)]
    return 10 * log10(v.reduce(0, +) / Double(v.count) + 1e-30)
  }
}

func mergeMidSide(_ mid: Matrix, _ side: Matrix) -> Matrix {
  let n = max(mid[0].count, side[0].count)
  let m = mid.map { padded($0, n) }
  let s = side.map { padded($0, n) }
  return [
    scale(add(m[0], s[0]), 0.5), scale(add(m[1], s[1]), 0.5), scale(subtract(m[0], s[0]), 0.5),
    scale(subtract(m[1], s[1]), 0.5),
  ]
}
func midPaths(_ k: Matrix) -> Matrix { [add(k[0], k[2]), add(k[1], k[3])] }
func sidePaths(_ k: Matrix) -> Matrix { [subtract(k[0], k[2]), subtract(k[1], k[3])] }

func fitEars(_ k: Matrix, _ ear: Double) throws -> Matrix {
  guard abs(ear - 1) >= 0.0001 else { return k }
  func smooth(_ p: [Double]) -> [Double] {
    let width = pow(2, 1 / 6.0)
    var sum = [0.0]
    for v in p { sum.append(sum.last! + v) }
    return p.indices.map { i in
      let a = min(i, Int(ceil(Double(i) / width)))
      let b = max(i + 1, min(p.count, Int(Double(i) * width) + 1))
      return 10 * log10(max(0, (sum[b] - sum[a]) / Double(b - a)) + 1e-30)
    }
  }
  return try k.map { path in
    guard path.contains(where: { $0 != 0 }) else { return path }
    let arrival = onset([path])
    let a = max(0, arrival - 12)
    let b = min(path.count, arrival + 145)
    let direct = Array(path[a..<b])
    let wd = (a..<b).map { cosineFall(Double($0 - arrival) / 48 - 2) }
    let p = DSP.spectrum(times(direct, wd), n: DSP.fftSize).prefix(DSP.fftSize / 2 + 1).map(\.power)
    let curve = p.map { 10 * log10($0 + 1e-30) }
    let timbre = smooth(p)
    let detail = subtract(curve, timbre)
    let moved = DSP.interpolate(DSP.frequencies, detail, at: scale(DSP.frequencies, ear))
    var response = curve
    for i in response.indices {
      let w = clamp(log(max(1, DSP.frequencies[i]) / 1500) / log(2.0), 0, 1)
      response[i] = timbre[i] + w * moved[i] + (1 - w) * detail[i]
    }
    for _ in 0..<4 {
      response = subtract(response, subtract(smooth(response.map { pow(10, $0 / 10) }), timbre))
    }
    let h = try DSP.minPhase(subtract(response, curve).map { clamp($0, -20, 20) }, taps: 512)
    let filtered = DSP.convolve(direct, h)
    var result = path
    for j in direct.indices { result[a + j] += wd[j] * (filtered[j] - direct[j]) }
    return result
  }
}

struct RoomStyle {
  let early: Double, middle: Double, late: Double, fade: (Double, Double)?, center: Double,
    height: Double
  let warm: Bool
}

extension PresetDesign {
  func elevation() throws -> [Double] {
    let vals = try JSONDecoder().decode(
      [Double].self, from: Data(contentsOf: root.appendingPathComponent("data/elevation.json")))
    guard vals.count == 60 else { throw DesignError("Invalid elevation response.") }
    return logGrid(vals, frequencies: (0..<60).map { 20 * pow(2, Double($0) / 6) })
  }
  func roomShape(_ paths: Matrix, _ style: RoomStyle, amount: Double, height: Double = 0) throws
    -> Matrix
  {
    let a = onset(paths)
    let n = paths[0].count
    let t = (0..<n).map { Double($0 - a) / 48 }
    let direct = t.map { cosineFall($0 - 2) }
    let gain = DSP.interpolate(
      [19, 21, 77, 83], [style.early, style.middle, style.middle, style.late], at: t)
    let roomGain = t.indices.map { i in
      let tail = style.fade.map { cosineFall((t[i] - $0.0) / ($0.1 - $0.0)) } ?? 1
      return (1 - direct[i]) * gain[i] * amount * tail
    }
    let warm =
      style.warm
      ? try DSP.minPhase(add(db("HS", 4000, -4, 0.6), db("HP", 120, 0, 0.6)), taps: 4096) : nil
    let high = height == 0 ? nil : try DSP.minPhase(scale(elevation(), height), taps: 4096)
    return paths.map { x in
      var reverb = times(x, roomGain)
      if let warm { reverb = Array(DSP.convolve(reverb, warm).prefix(n)) }
      if let high {
        let late = times(reverb, t.map { clamp(($0 - 15) / 10, 0, 1) })
        reverb = add(subtract(reverb, late), Array(DSP.convolve(late, high).prefix(n)))
      }
      return add(times(x, direct), reverb)
    }
  }

  func roomMatrix(
    _ front: Matrix, style: RoomStyle, amount: Double, width: Double, vocals: Double,
    center: Matrix?, centerMix: Double
  ) throws -> Matrix {
    let bm = try roomShape(front, style, amount: amount * style.center)
    let bs = try roomShape(front, style, amount: amount, height: style.height)
    var m = midPaths(bm)
    var s = sidePaths(bs)
    if let center, centerMix > 0 {
      var c = try roomShape(center, style, amount: amount * style.center)
      let d = onset(bm) - onset(c)
      c = c.map { d > 0 ? Array(repeating: 0, count: d) + $0 : Array($0.dropFirst(-d)) }
      let n = max(c[0].count, m[0].count)
      c = c.map { padded($0, n) }
      m = m.map { padded($0, n) }
      let level = bandRMS(c, 400, 1000)
      let ref = bandRMS(m, 400, 1000)
      if ref > 1e-12, level > 1e-12 {
        let polarity =
          zip(add(m[0], m[1]), add(c[0], c[1])).reduce(0) { $0 + $1.0 * $1.1 } < 0 ? -1.0 : 1.0
        m = (0..<2).map {
          add(scale(m[$0], 1 - centerMix), scale(c[$0], centerMix * polarity * ref / level))
        }
      }
    }
    var eqM = flat()
    var eqS = flat()
    if style.warm {
      let band = DSP.interpolate(
        [200, 300, 10000, 14000].map { log(Double($0)) }, [0, 1, 1, 0], at: octaveGrid.map(log))
      func compensation(_ original: Matrix, _ sum: Matrix) -> [Double] {
        let single = perceivedPower(original).map { $0 + 10 * log10(2) }
        return logGrid(times(subtract(single, perceivedPower(sum)).map { clamp($0, -6, 6) }, band))
      }
      eqM = compensation(bm, m)
      if width != 0, s.joined().contains(where: { $0 != 0 }) { eqS = compensation(bs, s) }
    }
    if vocals != 0 { eqM = add(eqM, db("PK", 2500, vocals, 0.9)) }
    if eqM.contains(where: { $0 != 0 }) {
      let h = try DSP.minPhase(eqM, taps: 4096)
      m = m.map { DSP.convolve($0, h) }
    }
    s = s.map { scale($0, width) }
    if eqS.contains(where: { $0 != 0 }) {
      let h = try DSP.minPhase(eqS, taps: 4096)
      s = s.map { DSP.convolve($0, h) }
    }
    return mergeMidSide(m, s)
  }
}

func lrcFilter(_ signal: [Double], _ frequency: Double, highpass: Bool) -> [Double] {
  let w = 2 * Double.pi * frequency / 48000
  let c = cos(w)
  let alpha = sin(w) / sqrt(2)
  let a0 = 1 + alpha
  let b0 = (highpass ? 1 + c : 1 - c) / (2 * a0)
  let b1 = (highpass ? -2 : 2) * b0
  let a1 = -2 * c / a0
  let a2 = (1 - alpha) / a0
  var result = signal
  for _ in 0..<2 {
    var z1 = 0.0
    var z2 = 0.0
    for i in result.indices {
      let x = result[i]
      let y = b0 * x + z1
      z1 = b1 * x - a1 * y + z2
      z2 = b0 * x - a2 * y
      result[i] = y
    }
  }
  return result
}

func directBass(_ k: Matrix, front: Matrix, hz: Double, width: Double) -> (Matrix, [Double]) {
  let center = midPaths(k)
  let onsetL = onset([front[0]])
  let onsetR = onset([front[3]])
  let arrivals = [onsetL, onsetR]
  let n = k[0].count + 12000
  let gains = center.map { bandRMS([$0], 400, 1000) }
  let nfft = DSP.powerOfTwo(max(k[0].count, 4096))
  let step = 48000 / Double(nfft)
  var polaritySum = 0.0
  for ear in 0..<2 {
    let h = DSP.spectrum(center[ear], n: nfft)
    let lo = Int(ceil(hz / sqrt(2) / step))
    let hi = min(nfft / 2, Int(hz * sqrt(2) / step))
    if lo <= hi {
      for b in lo...hi {
        let phase = 2 * .pi * Double(b * arrivals[ear]) / Double(nfft)
        polaritySum += (h[b].r * cos(phase) - h[b].i * sin(phase)) * gains[ear]
      }
    }
  }
  let sign = polaritySum < 0 ? -1.0 : 1
  let mixed = (0..<4).map { p -> [Double] in
    let ear = p % 2
    var dry = [Double](repeating: 0, count: n)
    dry[arrivals[ear]] = sign * gains[ear] * 0.5 * (1 + (p == 0 || p == 3 ? width : -width))
    return add(lrcFilter(dry, hz, highpass: false), lrcFilter(padded(k[p], n), hz, highpass: true))
  }
  let db = perceivedPower(midPaths(mixed))
  let middle = octaveGrid.indices.filter { (400...1000).contains(octaveGrid[$0]) }.map { db[$0] }
  let ref = middle.reduce(0, +) / Double(middle.count)
  let correction = octaveGrid.indices.map {
    clamp(ref - db[$0], -6, 6) * clamp(log(500 / octaveGrid[$0]) / log(500 / 300.0), 0, 1)
  }
  return (mixed, logGrid(correction))
}

func holdTimbre(_ k: Matrix, _ reference: Matrix) throws -> Matrix {
  func match(_ a: Matrix, _ b: Matrix) throws -> Matrix {
    let delta = subtract(perceivedPower(b), perceivedPower(a)).map { clamp($0, -6, 6) }
    let h = try DSP.minPhase(logGrid(delta), taps: 4096)
    return a.map { DSP.convolve($0, h) }
  }
  return try normalize(
    mergeMidSide(match(midPaths(k), midPaths(reference)), match(sidePaths(k), sidePaths(reference)))
  )
}

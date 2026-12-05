// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Shared-channel Equalizer APO, AutoEq and REW magnitude corrections on the 48 kHz design grid.
enum EQImport {
  private static let number = #"[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?"#
  private static func captures(_ pattern: String, _ text: String) -> [String]? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    else { return nil }
    return (0..<match.numberOfRanges).map { i in
      Range(match.range(at: i), in: text).map { String(text[$0]) } ?? ""
    }
  }

  static func lines(_ url: URL) throws -> [String] {
    let bytes = try Data(contentsOf: url)
    let utf16 = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff])
    guard var text = String(data: bytes, encoding: utf16 ? .utf16 : .utf8) else {
      throw BlendError("Cannot decode \(url.lastPathComponent) as UTF-8 or UTF-16.")
    }
    if text.first == "\u{feff}" { text.removeFirst() }
    return text.components(separatedBy: "\n").map {
      $0.prefix(while: { $0 != "#" }).trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  private static func graphic(_ text: String) throws -> [Double] {
    var points: [(x: Double, y: Double)] = []
    for pair in text.split(separator: ";") {
      let fields = pair.split(whereSeparator: \.isWhitespace)
      if fields.isEmpty { continue }
      guard fields.count == 2, let x = Double(fields[0]), let y = Double(fields[1]),
        x.isFinite, x > 0, y.isFinite
      else { throw BlendError("GraphicEQ needs positive frequencies and finite gains.") }
      points.append((log(x), y))
    }
    points.sort { $0.x < $1.x }
    guard let first = points.first, let last = points.last,
      zip(points, points.dropFirst()).allSatisfy({ $0.x < $1.x })
    else {
      throw BlendError("GraphicEQ needs frequency/gain pairs with distinct frequencies.")
    }
    var index = 0
    return (0...32768).map { bin in
      let f = log(max(1, Double(bin) * 48000 / 65536))
      if f <= first.x { return first.y }
      if f >= last.x { return last.y }
      while points[index + 1].x < f { index += 1 }
      let (a, b) = (points[index], points[index + 1])
      return a.y + (b.y - a.y) * ((f - a.x) / (b.x - a.x))
    }
  }

  private static func filter(_ text: String) throws -> [Double] {
    guard let args = captures(#"^([a-z]+)\s*(.*)$"#, text) else {
      throw BlendError("Expected a filter type after ON.")
    }
    let label = args[1].uppercased()
    let params = args[2].replacingOccurrences(of: ",", with: ".")
    let aliases = [
      "PEQ": "PK", "MODAL": "PK", "LSC": "LS", "LSQ": "LS", "HSC": "HS", "HSQ": "HS", "LPQ": "LP",
      "HPQ": "HP",
    ]
    let kind = aliases[label] ?? label
    guard ["PK", "LS", "HS", "LP", "HP", "BP", "NO"].contains(kind) else {
      throw BlendError("Unsupported active filter \(label).")
    }
    func field(_ key: String, _ suffix: String = "") throws -> Double? {
      if let m = captures(
        #"\b"# + key + #"\s*("# + number + #")\s*"# + suffix + #"(?=\s|$)"#, params),
        let value = Double(m[1]), value.isFinite
      {
        return value
      }
      if captures(#"\b"# + key + #"\b"#, params) != nil {
        throw BlendError("Invalid \(key) value.")
      }
      return nil
    }
    guard let freq = captures(#"\bFc\s*("# + number + #")\s*(k?)hz\b"#, params),
      let parsed = Double(freq[1])
    else { throw BlendError("Expected Fc in Hz.") }
    var fc = parsed * (freq[2].isEmpty ? 1 : 1000)
    let gain = try field("Gain", "(?:dB)?")
    let bandwidth = try field(#"BW\s+Oct"#)
    var q = try field("Q")
    let slope = captures("^(" + number + #")\s*dB\b"#, params).flatMap { Double($0[1]) }
    let forms = [slope, bandwidth, q].compactMap { $0 }
    guard fc > 0 && fc < 24000, forms.count <= 1, forms.allSatisfy({ $0.isFinite && $0 > 0 }) else {
      throw BlendError(
        "Expected Fc between 0 and 24 kHz and at most one positive Q, bandwidth or slope.")
    }
    if ["PK", "LS", "HS"].contains(kind) && gain == nil {
      throw BlendError("\(label) requires a gain.")
    }
    if kind == "LS" || kind == "HS" {
      guard bandwidth == nil else { throw BlendError("A shelf takes Q or a slope.") }
      let a = pow(10, (gain ?? 0) / 40)
      let invS =
        q.map { (1 / ($0 * $0) - 2) / (a + 1 / a) + 1 } ?? slope.map { 12 / $0 } ?? (1 / 0.9)
      if label == kind && (q != nil || slope != nil) {
        let factor = pow(10, abs(gain ?? 0) * invS / 80)
        fc = kind == "LS" ? fc * factor : fc / factor
      }
      q = q ?? 1 / sqrt((a + 1 / a) * (invS - 1) + 2)
    } else {
      guard slope == nil else { throw BlendError("Only shelf filters accept a slope.") }
      if let bandwidth {
        let w = 2 * Double.pi * fc / 48000
        q = 1 / (2 * sinh(log(2) / 2 * bandwidth * w / sin(w)))
      }
      if kind == "PK" && q == nil { throw BlendError("\(label) requires Q or BW Oct.") }
    }
    let quality = q ?? (kind == "NO" ? 30 : sqrt(0.5))
    guard fc > 0 && fc < 24000, quality.isFinite, quality > 0 else {
      throw BlendError("Filter is outside the design range.")
    }
    return BlendDSP.biquadDB(kind, frequency: fc, gain: gain ?? 0, q: quality)
  }

  static func curve(_ url: URL) throws -> [Double] {
    var db = [Double](repeating: 0, count: 32769)
    var count = 0
    for (i, line) in try lines(url).enumerated() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      do {
        let delta: [Double]
        if key == "graphiceq" {
          delta = try graphic(value)
        } else if captures(#"^filter\s*\d*$"#, key) != nil {
          if captures(#"^(?:off\b|on\s+none\b)"#, value) != nil { continue }
          guard let spec = captures(#"^on\s+(.+)$"#, value) else {
            throw BlendError("Expected ON or OFF.")
          }
          delta = try filter(spec[1])
        } else if ["channel", "include", "convolution", "copy", "delay", "if", "device", "stage"]
          .contains(key)
        {
          let channels = Set(
            value.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
          if key == "channel"
            && [Set(["all"]), Set(["l", "r"]), Set(["1", "2"])].contains(channels)
          {
            continue
          }
          throw BlendError("Export a standalone shared stereo EQ without \(key).")
        } else {
          continue
        }
        for bin in db.indices { db[bin] += delta[bin] }
        count += 1
      } catch {
        throw BlendError("\(url.lastPathComponent):\(i + 1): \(error.localizedDescription)")
      }
    }
    guard count > 0, db.allSatisfy(\.isFinite) else {
      throw BlendError("No valid active magnitude filters in \(url.path).")
    }
    return db
  }
}

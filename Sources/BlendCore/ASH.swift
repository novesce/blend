// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum ASH {
  static let apple = "HpCFs/FIRs_Stereo/Apple/HpCF_Apple_AirPods_Max__Average.wav"
  private static let fm = FileManager.default
  static var cache: URL {
    let xdg = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"]
    let base = xdg.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
    return (base ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache"))
      .appendingPathComponent("ashbuild")
  }

  static func index() throws -> [String] {
    let saved = cache.appendingPathComponent("files.txt")
    if let text = try? String(contentsOf: saved, encoding: .utf8), !text.isEmpty {
      return text.split(separator: "\n").map(String.init)
    }
    let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: temp) }
    try SystemTool.run(
      "git",
      [
        "clone", "--quiet", "--depth=1", "--filter=blob:none", "--no-checkout",
        "https://github.com/ShanonPearce/ASH-Listening-Set", temp.path,
      ])
    let bytes = try SystemTool.run(
      "git",
      ["-c", "core.quotePath=false", "-C", temp.path, "ls-tree", "-r", "HEAD", "--name-only"])
    guard let text = String(data: bytes, encoding: .utf8), text.contains("BRIRs/") else {
      throw BlendError("ASH returned an invalid measurement index.")
    }
    try fm.createDirectory(at: cache, withIntermediateDirectories: true)
    try bytes.write(to: saved, options: .atomic)
    return text.split(separator: "\n").map(String.init)
  }

  static func measurement(_ path: String) throws -> (rate: Int, channels: [[Double]]) {
    let components = path.components(separatedBy: "/")
    guard path.hasSuffix(".wav"),
      !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    else {
      throw BlendError("Invalid ASH measurement path.")
    }
    let file = cache.appendingPathComponent("files").appendingPathComponent(path)
    if fm.fileExists(atPath: file.path), let result = try? BlendDSP.readWAV(file) { return result }
    let url = URL(string: "https://raw.githubusercontent.com/ShanonPearce/ASH-Listening-Set/main/")!
      .appendingPathComponent(path)
    let parent = file.deletingLastPathComponent()
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let temp = parent.appendingPathComponent(".\(UUID().uuidString).wav")
    defer { try? fm.removeItem(at: temp) }
    try SystemTool.run(
      "curl",
      [
        "--fail", "--silent", "--show-error", "--location", "--max-time", "60",
        "--output", temp.path, url.absoluteString,
      ])
    let checked = try BlendDSP.readWAV(temp)
    try Data(contentsOf: temp).write(to: file, options: .atomic)
    return checked
  }

  static func models(_ files: [String]) -> [String: [String: String]] {
    var result: [String: [String: String]] = [:]
    for path in files where path.hasPrefix("HpCFs/FIRs_Stereo/") && path.hasSuffix(".wav") {
      let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
      let words = String(stem.dropFirst(stem.hasPrefix("HpCF_") ? 5 : 0)).components(
        separatedBy: "__")
      let name = words[0].replacingOccurrences(of: "_", with: " ")
      result[name, default: [:]][words.count > 1 ? words[1] : "-"] = path
    }
    return result
  }

  private static func matches(_ query: String, in models: [String: [String: String]]) -> [String] {
    let words = query.lowercased().replacingOccurrences(of: "_", with: " ").split(
      whereSeparator: \.isWhitespace)
    return models.keys.filter { name in
      let lower = name.lowercased()
      return words.allSatisfy { lower.contains($0) }
        || lower.replacingOccurrences(of: " ", with: "").contains(words.joined())
    }.sorted()
  }

  private static func pick(_ query: String, from models: [String: [String: String]]) throws -> (
    String, String
  )? {
    var hits = matches(query, in: models)
    let compact = query.lowercased().filter { !$0.isWhitespace && $0 != "_" }
    let exact = hits.filter {
      let all = $0.lowercased().split(separator: " ")
      return all.joined() == compact || all.dropFirst().joined() == compact
    }
    if exact.count == 1 { hits = exact }
    guard let first = hits.first, let samples = models[first] else { return nil }
    guard hits.count == 1 else {
      throw BlendError(
        "Several measurements match \(query). Choose a model from:\n"
          + hits.prefix(40).joined(separator: "\n"))
    }
    let key = samples["Average"] ?? samples["-"] ?? samples[samples.keys.sorted().first!]!
    return (first, key)
  }

  static func headphone(_ query: String, customEQ: Bool, eqURL: URL? = nil, resources: URL? = nil)
    throws -> (model: String, path: String?, factory: String?)
  {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if query.isEmpty || query.lowercased() == "none" { return ("Universal", nil, nil) }
    try BlendLibrary.checkedName(query)
    var key = query.lowercased().filter { !$0.isWhitespace && $0 != "_" && $0 != "-" }
    if key.hasPrefix("apple") { key.removeFirst(5) }
    if key == "airpodsmax" || key == "airpodsmax2" {
      return (key.hasSuffix("2") ? "AirPods Max 2" : "AirPods Max", apple, nil)
    }
    let available = try models(index())
    if let (model, path) = try pick(query, from: available) { return (model, path, nil) }
    if ["steelseriesarctisnovaprowireless", "arctisnovaprowireless"].contains(key) {
      guard let (_, path) = try pick("SteelSeries Arctis Nova Pro", from: available) else {
        throw BlendError("ASH is missing the wired Arctis Nova Pro reference.")
      }
      let base = try resources ?? BlendLibrary.resourceRoot()
      let factory = base.appendingPathComponent("Arctis Nova Pro Wireless.txt")
      let eqGraphic = try eqURL.flatMap {
        try EQImport.lines($0).first { $0.lowercased().hasPrefix("graphiceq:") }
      }
      let same =
        try eqGraphic != nil
        && eqGraphic?.lowercased()
          == EQImport.lines(factory).first { $0.lowercased().hasPrefix("graphiceq:") }?.lowercased()
      return ("SteelSeries Arctis Nova Pro Wireless", path, same ? nil : factory.path)
    }
    return (query + (customEQ ? ", custom EQ" : ", uncalibrated"), nil, nil)
  }

  static func isArctisBass(_ url: URL?, resources: URL) throws -> Bool {
    guard let url else { return false }
    return try EQImport.lines(url).filter { !$0.isEmpty }
      == EQImport.lines(resources.appendingPathComponent("Arctis Nova Pro Wireless Bass.txt"))
      .filter { !$0.isEmpty }
  }

  static func eqCurve(_ url: URL) throws -> [Double] { try EQImport.curve(url) }

  static func headphoneList(_ query: String) throws -> [String] {
    let list = try models(index())
    return matches(query, in: list).map { name in
      let samples = list[name]!.keys.sorted()
      return samples == ["-"]
        ? name : name + "   (samples: " + samples.joined(separator: ", ") + ")"
    }
  }

  static func roomList() throws -> [String] {
    var heads: [String: Set<String>] = [:]
    for file in try index() where file.hasPrefix("BRIRs/") && file.hasSuffix("_True_Stereo.wav") {
      let parts = (file as NSString).lastPathComponent.components(separatedBy: "_")
      if parts.count == 5 { heads[parts[1], default: []].insert(parts[2]) }
    }
    return heads.keys.sorted().map { room in
      "\(room)  \(roomInfo[room] ?? "")  heads: \(heads[room]!.sorted().joined(separator: " "))"
    }
  }
}

private let roomInfo: [String: String] = [
  "R01": "Room Calypso, TU Berlin listening room  RT60 0.31 s",
  "R02": "WDR Control Room 1  RT60 0.24 s",
  "R03": "WDR Control Room 7  RT60 0.27 s",
  "R04": "Salford listening room  RT60 0.26 s",
  "R05": "Audio Lab, Uni Rostock  RT60 0.44 s",
  "R06": "Seminar Room, TU Ilmenau  RT60 0.44 s",
  "R07": "Conference Room, TU Ilmenau  RT60 0.40 s",
  "R08": "Room Spirit, TU Berlin  RT60 0.37-0.54 s",
  "R09": "Adream Laboratory, LAAS-CNRS  RT60 0.41-0.70 s",
  "R10": "Auditorium 3, TU Berlin  RT60 0.42-0.74 s",
  "R11": "WDR Small Broadcast Studio  RT60 0.39-0.70 s",
  "R12": "Office, Uni Surrey  RT60 0.35 s",
  "R13": "Classroom, Uni Surrey  RT60 0.36 s",
  "R14": "Seminar Room, Uni Surrey  RT60 0.40-0.65 s",
  "R15": "Room HU201, TU Ilmenau  RT60 0.38-0.69 s",
  "R16": "Rehab Room, TU Ilmenau  RT60 0.40 s",
  "R17": "Coupled Rooms, RWTH Aachen  RT60 0.38 s",
  "R18": "Small Room I (virtual)  RT60 0.40 s",
  "R19": "TV Studio, TU Ilmenau  RT60 0.42-0.59 s",
  "R20": "Small Room A (virtual)  RT60 0.37 s",
  "R21": "Small Room B (virtual)  RT60 0.38 s",
  "R22": "Small Room H (virtual)  RT60 0.35 s",
  "R23": "Small Room C (virtual)  RT60 0.37 s",
  "R24": "Small Room D (virtual)  RT60 0.33 s",
  "R25": "Small Room E (virtual)  RT60 0.37 s",
  "R26": "Studio A (virtual)  RT60 0.41 s",
  "R27": "Lecture Room (virtual)  RT60 0.46 s",
  "R28": "Small Room F (virtual)  RT60 0.43 s",
  "R29": "Small Room G (virtual)  RT60 0.43 s",
  "R30": "Laboratory (virtual)  RT60 0.38 s",
  "R31": "Small Room J (virtual)  RT60 0.43 s",
  "R32": "ASH Listening Room (virtual)  RT60 0.35 s",
  "R33": "Studio B (virtual)  RT60 0.39 s",
  "R34": "Small Room K (virtual)  RT60 0.40 s",
  "R35": "Studio C (virtual)  RT60 0.44 s",
]

// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Glibc

public enum BlendSpectrogram {
  static let size = 8192, hop = 1024, rate = 48000, rows = 256
  static let window: [Double] = (0..<size).map {
    (1 - cos(2 * .pi * Double($0) / Double(size - 1))) * 2 / Double(size - 1)
  }
  static let edges = (0...rows).map { 20 * pow(1000, Double($0) / Double(rows)) }

  static func power(left: [Double], right: [Double]) -> [Double] {
    let l = BlendDSP.spectrum(zip(left, window).map(*), n: size)
    let r = BlendDSP.spectrum(zip(right, window).map(*), n: size)
    let powers = (0...size / 2).map { max(l[$0].power, r[$0].power) }
    let bins = Double(size) / Double(rate)
    return (0..<rows).map { row in
      let lower = Int(ceil(edges[row] * bins))
      let upper =
        row == rows - 1 ? Int(floor(edges[row + 1] * bins)) + 1 : Int(ceil(edges[row + 1] * bins))
      if upper > lower { return powers[lower..<upper].max() ?? 0 }
      let centre = sqrt(edges[row] * edges[row + 1]) * bins
      let x = Int(centre)
      return powers[x] + (powers[x + 1] - powers[x]) * (centre - Double(x))
    }
  }

  static func monitor(sinks: [[String: Any]], defaultSink: String, graph: [[String: Any]]) throws
    -> String
  {
    var names: [String: String] = [:]
    var byNode: [String: String] = [:]
    var nodes: [Int: String] = [:]
    for sink in sinks {
      guard let name = sink["name"] as? String, name != "easyeffects_sink",
        let monitor = sink["monitor_source"] as? String
      else { continue }
      names[name] = monitor
      let properties = sink["properties"] as? [String: Any]
      byNode[properties?["node.name"] as? String ?? name] = monitor
    }
    for node in graph where node["type"] as? String == "PipeWire:Interface:Node" {
      guard let id = node["id"] as? Int, let info = node["info"] as? [String: Any],
        let props = info["props"] as? [String: Any], let name = props["node.name"] as? String
      else { continue }
      nodes[id] = name
    }
    var linked: Set<String> = []
    for link in graph where link["type"] as? String == "PipeWire:Interface:Link" {
      guard let info = link["info"] as? [String: Any], let source = info["output-node-id"] as? Int,
        nodes[source] == "ee_soe_output_level", let dest = info["input-node-id"] as? Int,
        let name = nodes[dest], let monitor = byNode[name],
        !["error", "unlinked"].contains(info["state"] as? String ?? "")
      else { continue }
      linked.insert(monitor)
    }
    if linked.count == 1 { return linked.first! }
    if !nodes.values.contains("ee_soe_output_level")
      && !sinks.contains(where: { $0["name"] as? String == "easyeffects_sink" }),
      let monitor = names[defaultSink]
    {
      return monitor
    }
    if names.count == 1 { return names.values.first! }
    throw BlendError(
      "Select an output with --source NAME. Available monitors: \(names.values.sorted().joined(separator: ", "))."
    )
  }

  private static func defaultMonitor() throws -> String {
    let data = try SystemTool.run("pactl", ["-f", "json", "list", "sinks"])
    guard let sinks = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      throw BlendError("pactl returned an invalid sink list.")
    }
    let name = try String(decoding: SystemTool.run("pactl", ["get-default-sink"]), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let graph =
      (try? JSONSerialization.jsonObject(with: SystemTool.run("pw-dump", []))) as? [[String: Any]]
      ?? []
    return try monitor(sinks: sinks, defaultSink: name, graph: graph)
  }

  public static let help = """
    blend-audio spectrogram [--pre | --source NAME] [--seconds 12] [--floor -100]
                            [--save PATH.png --frames COUNT]

    Displays 20 Hz–20 kHz on a logarithmic scale. Each band shows the louder ear.
    The default monitors the routed EasyEffects output. Use --pre for its input.
    Playback display uses ffplay. Saving an image uses ffmpeg.
    """

  public static func run(_ args: [String]) throws {
    if args == ["--help"] {
      print(help)
      return
    }
    var options: [String: String] = [:]
    var pre = false
    var index = 0
    while index < args.count {
      let key = args[index]
      index += 1
      if key == "--pre" {
        pre = true
        continue
      }
      guard ["--source", "--seconds", "--floor", "--frames", "--save"].contains(key),
        index < args.count
      else {
        throw BlendError("Unknown or incomplete spectrogram option \(key).")
      }
      options[key] = args[index]
      index += 1
    }
    guard let seconds = Double(options["--seconds"] ?? "12"), seconds.isFinite,
      (Double(hop) / Double(rate)...120).contains(seconds),
      let floor = Double(options["--floor"] ?? "-100"), floor.isFinite, floor < -20,
      let frames = Int(options["--frames"] ?? "60"), frames > 0
    else {
      throw BlendError(
        "Choose 0.022–120 seconds, a floor below −20 dBFS and a positive frame count.")
    }
    guard !pre || options["--source"] == nil else { throw BlendError("Choose --pre or --source.") }
    let source = try options["--source"] ?? (pre ? "easyeffects_sink.monitor" : defaultMonitor())
    do { try SystemTool.run("pactl", ["get-source-mute", source]) } catch {
      throw BlendError("Cannot access \(source). Check pactl list short sources.")
    }
    let save = options["--save"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    let cols = max(1, Int(seconds * Double(rate) / Double(hop)))
    guard let recorder = SystemTool.location("parec"),
      let renderer = SystemTool.location(save == nil ? "ffplay" : "ffmpeg")
    else {
      throw BlendError("The spectrogram needs parec and FFmpeg.")
    }
    signal(SIGPIPE, SIG_IGN)
    let rec = Process()
    let viewer = Process()
    let capture = Pipe()
    let pixels = Pipe()
    rec.executableURL = recorder
    rec.arguments = [
      "-d", source, "--property=node.dont-fallback=true", "--property=node.dont-reconnect=true",
      "--rate=48000", "--channels=2", "--format=float32le", "--latency-msec=30",
    ]
    rec.standardOutput = capture
    viewer.executableURL = renderer
    let video = [
      "-hide_banner", "-loglevel", "error", "-f", "rawvideo", "-pixel_format", "rgb24",
      "-video_size", "\(cols)x\(rows)", "-framerate", "12",
    ]
    let scale = "scale=960:448:flags=neighbor,pad=1035:490:65:12"
    let ticks: [(Double, String)] = [
      (20, "20 Hz"), (100, "100"), (500, "500"), (1000, "1 kHz"), (5000, "5k"), (20000, "20k"),
    ]
    let labels = ticks.map { hz, label in
      "drawtext=text='\(label)':x=6:y=\(Int(451 - 445 * log(hz / 20) / log(1000))):fontcolor=white:fontsize=13"
    }
    let axis =
      "drawtext=text='\(String(format: "%.2g", seconds)) seconds ago':x=65:y=466:fontcolor=white:fontsize=13,drawtext=text='Now':x=992:y=466:fontcolor=white:fontsize=13"
    let filter = ([scale] + labels + [axis]).joined(separator: ",")
    let temp = save?.deletingLastPathComponent().appendingPathComponent(
      ".blend-\(UUID().uuidString).png")
    defer { if let temp { try? FileManager.default.removeItem(at: temp) } }
    if let temp {
      viewer.arguments =
        video + ["-i", "pipe:0", "-vf", filter, "-frames:v", "1", "-update", "1", "-y", temp.path]
    } else {
      viewer.arguments =
        video + [
          "-window_title", "Blend spectrogram · \(source) · \(floor) to −20 dBFS", "-vf", filter,
          "-i", "pipe:0",
        ]
    }
    viewer.standardInput = pixels
    try rec.run()
    defer {
      if rec.isRunning { rec.terminate() }
      // Drain a pending PulseAudio write before closing its pipe.
      _ = try? capture.fileHandleForReading.readToEnd()
      rec.waitUntilExit()
      try? capture.fileHandleForReading.close()
    }
    try viewer.run()
    defer {
      try? pixels.fileHandleForWriting.close()
      if viewer.isRunning { viewer.terminate() }
      viewer.waitUntilExit()
    }
    var left = [Double](repeating: 0, count: size)
    var right = left
    var history = [UInt8](repeating: 0, count: rows * cols)
    var column = 0
    var blocks = 0
    while viewer.isRunning {
      var block = Data()
      while block.count < hop * 8,
        let part = try capture.fileHandleForReading.read(upToCount: hop * 8 - block.count),
        !part.isEmpty
      {
        block.append(part)
      }
      guard block.count == hop * 8 else { throw BlendError("Audio capture from \(source) ended.") }
      left.removeFirst(hop)
      right.removeFirst(hop)
      block.withUnsafeBytes { bytes in
        for i in 0..<hop {
          func sample(_ channel: Int) -> Double {
            let bits = bytes.loadUnaligned(fromByteOffset: 8 * i + channel * 4, as: UInt32.self)
            let value = Float(bitPattern: UInt32(littleEndian: bits))
            return value.isFinite ? Double(value) : 0
          }
          left.append(sample(0))
          right.append(sample(1))
        }
      }
      let bands = power(left: left, right: right)
      for band in 0..<rows {
        let db = 10 * log10(max(1e-18, bands[band]))
        history[(rows - 1 - band) * cols + column] = UInt8(
          min(255, max(0, (db - floor) / (-20 - floor) * 255)))
      }
      column = (column + 1) % cols
      blocks += 1
      guard save == nil ? blocks % 4 == 0 : blocks >= frames else { continue }
      var image = Data(capacity: rows * cols * 3)
      for row in 0..<rows {
        for x in 0..<cols {
          let value = Int(history[row * cols + (column + x) % cols])
          image.append(UInt8(min(255, value * 2)))
          image.append(UInt8(max(0, min(255, value * 2 - 120))))
          image.append(UInt8(min(255, value < 75 ? value : max(0, value * 3 - 550))))
        }
      }
      do { try pixels.fileHandleForWriting.write(contentsOf: image) } catch {
        if save == nil && !viewer.isRunning { break }
        throw error
      }
      if let save, let temp {
        try pixels.fileHandleForWriting.close()
        viewer.waitUntilExit()
        guard viewer.terminationStatus == 0 else {
          throw BlendError("FFmpeg could not render the spectrogram.")
        }
        try Data(contentsOf: temp).write(to: save, options: .atomic)
        return
      }
    }
    guard save == nil && viewer.terminationStatus == 0 else {
      throw BlendError("Spectrogram renderer exited before receiving audio.")
    }
  }
}

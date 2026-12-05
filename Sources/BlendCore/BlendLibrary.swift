// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct BlendError: LocalizedError, CustomStringConvertible {
  public let description: String
  public var errorDescription: String? { description }
  public init(_ message: String) { description = message }
}

/// Invoke a desktop tool without a shell. Drain stdout before waiting (the ASH index exceeds a pipe buffer).
enum SystemTool {
  static func location(_ name: String) -> URL? {
    let paths = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
    return paths.split(separator: ":").map {
      URL(fileURLWithPath: String($0)).appendingPathComponent(name)
    }
    .first { FileManager.default.isExecutableFile(atPath: $0.path) }
  }

  @discardableResult
  static func run(_ name: String, _ arguments: [String]) throws -> Data {
    guard let executable = location(name) else {
      throw BlendError("Install \(name) to use this command.")
    }
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let result = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw BlendError("\(name) failed with exit status \(process.terminationStatus).")
    }
    return result
  }
}

public struct BlendPreset: Sendable, Hashable {
  public let name: String
  public let url: URL
  public init(name: String, url: URL) {
    self.name = name
    self.url = url
  }
}

public enum BlendLibrary {
  private static let fm = FileManager.default
  public static func resourceRoot() throws -> URL {
    let env = ProcessInfo.processInfo.environment
    var candidates: [URL] = []
    if let override = env["BLEND_RESOURCE_DIR"], !override.isEmpty {
      candidates = [URL(fileURLWithPath: override)]
    } else {
      // Executable-relative discovery supports both user and distro installations.
      let executable = URL(fileURLWithPath: try fm.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
      let parent = executable.deletingLastPathComponent()
      candidates.append(
        parent.deletingLastPathComponent().appendingPathComponent("share/blend-audio"))
      var directory = parent
      while directory.path != "/" {
        if fm.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
          candidates.append(directory)
          break
        }
        directory.deleteLastPathComponent()
      }
      candidates.append(URL(fileURLWithPath: "/usr/share/blend-audio"))
    }
    guard
      let root = candidates.first(where: {
        fm.fileExists(atPath: $0.appendingPathComponent("data/voicings.json").path)
          && fm.fileExists(atPath: $0.appendingPathComponent("presets").path)
      })
    else {
      throw BlendError(
        "Blend's preset library could not be located. Set BLEND_RESOURCE_DIR to the installed data directory or repository root."
      )
    }
    return root
  }

  public static func catalog() throws -> [BlendPreset] { try catalog(in: resourceRoot()) }

  static func catalog(in root: URL) throws -> [BlendPreset] {
    var result: [BlendPreset] = []
    for dir in ["presets", "headset-presets"] {
      let folder = root.appendingPathComponent(dir)
      guard
        let files = fm.enumerator(
          at: folder, includingPropertiesForKeys: [.isRegularFileKey],
          options: [.skipsHiddenFiles])
      else { continue }
      for case let url as URL in files where url.pathExtension.lowercased() == "json" {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
          continue
        }
        result.append(BlendPreset(name: url.deletingPathExtension().lastPathComponent, url: url))
      }
    }
    return result.sorted { $0.name < $1.name }
  }

  static func checkedName(_ name: String) throws {
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      ![".", ".."].contains(name), !name.contains("/"),
      name.rangeOfCharacter(from: .controlCharacters) == nil
    else {
      throw BlendError("Use a preset name without path separators or control characters.")
    }
  }

  public static func validPreset(_ data: Data) throws {
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let output = json["output"] as? [String: Any],
      let order = output["plugins_order"] as? [String],
      Set(order).count == order.count, order.allSatisfy({ output[$0] is [String: Any] })
    else {
      throw BlendError(
        "The file must contain an EasyEffects output preset with a valid plugins_order.")
    }
  }

  public static var defaultDirectory: URL {
    let home = fm.homeDirectoryForCurrentUser
    let flatpak = home.appendingPathComponent(
      ".var/app/com.github.wwmm.easyeffects/data/easyeffects")
    var isDirectory: ObjCBool = false
    if fm.fileExists(atPath: flatpak.path, isDirectory: &isDirectory), isDirectory.boolValue {
      return flatpak
    }
    let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
    let data = xdg.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
    return (data ?? home.appendingPathComponent(".local/share")).appendingPathComponent(
      "easyeffects")
  }

  /// Destination is the EasyEffects data directory. Installation never changes the active preset.
  @discardableResult
  public static func write(_ data: Data, named name: String, to directory: URL? = nil) throws -> URL
  {
    try checkedName(name)
    try validPreset(data)
    let output = (directory ?? defaultDirectory).appendingPathComponent("output", isDirectory: true)
    try fm.createDirectory(at: output, withIntermediateDirectories: true)
    let url = output.appendingPathComponent(name + ".json")
    try data.write(to: url, options: .atomic)
    return url
  }

  @discardableResult
  public static func install(_ preset: BlendPreset, to directory: URL? = nil) throws -> URL {
    try write(Data(contentsOf: preset.url), named: preset.name, to: directory)
  }

  /// Install to the selected native/Flatpak EasyEffects library, then request playback.
  public static func apply(_ preset: BlendPreset) throws {
    try install(preset)
    let flatpak = fm.homeDirectoryForCurrentUser.appendingPathComponent(
      ".var/app/com.github.wwmm.easyeffects/data/easyeffects")
    if defaultDirectory.standardizedFileURL == flatpak.standardizedFileURL {
      try SystemTool.run("flatpak", ["run", "com.github.wwmm.easyeffects", "-l", preset.name])
    } else {
      try SystemTool.run("easyeffects", ["-l", preset.name])
    }
  }
}

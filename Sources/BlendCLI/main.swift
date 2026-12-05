import BlendCore
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Glibc

private func locate(_ name: String) throws -> BlendPreset {
  let url = URL(fileURLWithPath: (name as NSString).expandingTildeInPath)
  if url.pathExtension.lowercased() == "json", FileManager.default.fileExists(atPath: url.path) {
    return BlendPreset(name: url.deletingPathExtension().lastPathComponent, url: url)
  }
  guard let item = try BlendLibrary.catalog().first(where: { $0.name == name }) else {
    throw BlendError(
      "No bundled preset named '\(name)'. Use blend-audio list or supply a JSON file.")
  }
  return item
}

private func run(_ args: [String]) throws {
  switch args.first {
  case "-h", "--help", "help":
    print(BlendArguments.help)
  case "spectrogram":
    try BlendSpectrogram.run(Array(args.dropFirst()))
  case "list":
    guard args.count == 1 else { throw BlendError("Usage: blend-audio list") }
    for item in try BlendLibrary.catalog() { print(item.name) }
  case "install", "apply":
    guard args.count >= 2 else { throw BlendError("Supply a preset name or a JSON file.") }
    let item = try locate(args[1])
    if args[0] == "apply" {
      guard args.count == 2 else { throw BlendError("Usage: blend-audio apply NAME") }
      try BlendLibrary.apply(item)
      print("Loaded \(item.name) in EasyEffects.")
    } else {
      let options = try BlendArguments.parse(Array(args.dropFirst(2)))
      guard options.flags.isEmpty, Set(options.values.keys).isSubset(of: ["ee-dir", "out"]) else {
        throw BlendError("Usage: blend-audio install NAME [--out DIR]")
      }
      let url = try BlendLibrary.install(item, to: destination(options))
      print(url.path)
    }
  default:
    let options = try BlendArguments.parse(args)
    if options.flags.contains("list-rooms") {
      for room in try BlendArguments.listRooms() { print(room) }
      return
    }
    if let query = options.values["find-hp"] {
      for hp in try BlendArguments.findHeadphones(query) { print(hp) }
      return
    }
    let rendered = try BlendGenerator.generate(options, resources: BlendLibrary.resourceRoot())
    for preset in rendered {
      let url = try BlendLibrary.write(preset.data, named: preset.name, to: destination(options))
      print(url.path)
    }
  }
}

private func destination(_ options: GenerationOptions) -> URL? {
  (options.values["out"] ?? options.values["ee-dir"]).map {
    URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)
  }
}

do { try run(Array(CommandLine.arguments.dropFirst())) } catch {
  FileHandle.standardError.write(Data("Blend: \(error.localizedDescription)\n".utf8))
  exit(EXIT_FAILURE)
}

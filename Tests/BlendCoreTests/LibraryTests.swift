// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import BlendCore

final class LibraryTests: XCTestCase {
  private var temporary: URL!
  override func setUpWithError() throws {
    temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
  }
  override func tearDownWithError() throws { try FileManager.default.removeItem(at: temporary) }

  func testBundleExportsAndInterruptionSafety() throws {
    let presets = try BlendLibrary.catalog()
    XCTAssertEqual(presets.count, Set(presets.map(\.name)).count)
    XCTAssertTrue(presets.contains { $0.name.contains("Universal, Combined Bass Tactile") })
    XCTAssertTrue(presets.contains { $0.name.contains("Galaxy Buds4 Pro") })
    for preset in presets {
      let file = try BlendLibrary.install(preset, to: temporary)
      let original = try Data(contentsOf: preset.url)
      XCTAssertEqual(try Data(contentsOf: file), original)
      XCTAssertThrowsError(
        try BlendLibrary.write(Data("{}".utf8), named: preset.name, to: temporary))
      XCTAssertEqual(try Data(contentsOf: file), original)
    }
    XCTAssertThrowsError(
      try BlendLibrary.install(BlendPreset(name: "../escaped", url: presets[0].url), to: temporary))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: temporary.appendingPathComponent("escaped.json").path))
  }

  func testCLIParsing() throws {
    let options = try BlendArguments.parse([
      "--atmos", "--angle=45", "--bass", "-2", "--name", "Living room",
    ])
    XCTAssertEqual(
      options.values, ["atmos": "0.75", "angle": "45", "bass": "-2", "name": "Living room"])
    XCTAssertEqual(try BlendArguments.parse(["--surround", "0"]).values["surround"], "0")
    for invalid in [
      ["--hp", "left", "--universal"], ["--unknown"], ["--hp"], ["--ir-rate", "--tight-kick"],
      ["--tight-kick=yes"], ["--angle", "30.1"], ["--name", "../gone"],
    ] {
      XCTAssertThrowsError(try BlendArguments.parse(invalid), "\(invalid)")
    }
  }

  func testCalibrationImport() throws {
    let file = temporary.appendingPathComponent("headphone.txt")
    let text =
      "Preamp: -12 dB\nChannel: L R\nFilter 1: OFF PK Fc 100 Hz Gain 8 dB Q 1\nFilter 2: ON PK Fc 1.5 kHz Gain 3 dB Q 1.2\nGraphicEQ: 20 -1; 20000 -1\n"
    try XCTUnwrap(text.data(using: .utf16)).write(to: file)
    let curve = try ASH.eqCurve(file)
    XCTAssertEqual(curve[2048], 2, accuracy: 0.00001)
    XCTAssertEqual(curve[0], -1, accuracy: 0.00001)
    for invalid in [
      "Channel: L\nFilter: ON PK Fc 400 Hz Gain 3 dB Q 1",
      "Filter: ON PK Fc 130 Hz Gain NaN dB Q 1", "GraphicEQ: 10 1; 10 2",
      "Filter: ON PK Fc 120 Hz Gain 3 dB",
    ] {
      try invalid.write(to: file, atomically: true, encoding: .utf8)
      XCTAssertThrowsError(try ASH.eqCurve(file))
    }
  }

  func testStereoSpectrogramMeasuresOppositeAndIndependentTones() {
    func tone(_ hz: Double, _ amp: Double) -> [Double] {
      (0..<BlendSpectrogram.size).map { sin(2 * .pi * hz * Double($0) / 48000) * amp }
    }
    let left = tone(1500, 0.5)
    let right = tone(6000, 0.25)
    let same = BlendSpectrogram.power(left: left, right: left)
    XCTAssertEqual(same, BlendSpectrogram.power(left: left, right: left.map(-)))
    let stereo = BlendSpectrogram.power(left: left, right: right)
    for (hz, amp) in [(1500.0, 0.5), (6000.0, 0.25)] {
      let row = BlendSpectrogram.edges.firstIndex(where: { $0 > hz })! - 1
      XCTAssertEqual(stereo[row], amp * amp, accuracy: 1e-6)
    }
    XCTAssertEqual(
      BlendSpectrogram.power(left: tone(22500, 1), right: tone(22500, 1)).max()!, 0, accuracy: 1e-10
    )
  }

  func testMonitorTracksActualOutputLink() throws {
    let headset: [String: Any] = [
      "name": "headset", "monitor_source": "ear-tap", "properties": ["node.name": "bluez.1"],
    ]
    let speaker: [String: Any] = ["name": "speaker", "monitor_source": "room-tap"]
    let sinks = [headset, speaker, ["name": "easyeffects_sink", "monitor_source": "pre"]]
    func node(_ id: Int, _ name: String) -> [String: Any] {
      ["id": id, "type": "PipeWire:Interface:Node", "info": ["props": ["node.name": name]]]
    }
    func link(_ id: Int) -> [String: Any] {
      [
        "type": "PipeWire:Interface:Link",
        "info": ["input-node-id": id, "output-node-id": 1, "state": "active"],
      ]
    }
    let graph = [node(1, "ee_soe_output_level"), node(2, "bluez.1"), node(3, "speaker"), link(2)]
    XCTAssertEqual(
      try BlendSpectrogram.monitor(sinks: sinks, defaultSink: "speaker", graph: graph), "ear-tap")
    XCTAssertThrowsError(
      try BlendSpectrogram.monitor(sinks: sinks, defaultSink: "speaker", graph: graph + [link(3)]))
    XCTAssertEqual(
      try BlendSpectrogram.monitor(sinks: [speaker, headset], defaultSink: "speaker", graph: []),
      "room-tap")
    XCTAssertThrowsError(
      try BlendSpectrogram.monitor(sinks: sinks, defaultSink: "speaker", graph: []))
  }

  func testSavedTactileAndCombinedPreserveListeningControls() throws {
    let root = try BlendLibrary.resourceRoot()
    for profile in ["combined", "tactile"] {
      let options = try BlendArguments.parse([
        "--tight-kick", "--hp", "AirPods Max 2", "--bass-profile", profile, "--compute", "cpu",
      ])
      let item = try XCTUnwrap(BlendGenerator.generate(options, resources: root).first)
      let original = try Data(contentsOf: root.appendingPathComponent("presets/\(item.name).json"))
      let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? NSDictionary)
      XCTAssertEqual(try JSONSerialization.jsonObject(with: item.data) as? NSDictionary, expected)

      let universal = try BlendArguments.parse([
        "--tight-kick", "--universal", "--bass-profile", profile, "--compute", "cpu",
      ])
      let exported = try XCTUnwrap(BlendGenerator.generate(universal, resources: root).first)
      let output = try XCTUnwrap(
        (JSONSerialization.jsonObject(with: exported.data) as? [String: NSDictionary])?["output"])
      let ref = try XCTUnwrap(expected["output"] as? NSDictionary)
      for key in ["midside_equalizer#0", "limiter#0"] {
        XCTAssertEqual(output[key] as? NSDictionary, ref[key] as? NSDictionary)
      }
      XCTAssertEqual(
        output["plugins_order"] as? [String],
        ["midside_equalizer#0", "equalizer#0", "limiter#0", "level_meter#0"])
    }
  }
}

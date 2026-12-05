import Foundation
// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import BlendCore

final class GenerationTests: XCTestCase {
  private func design(_ args: [String]) throws -> (name: String, body: [String: Any]) {
    let opts = try BlendArguments.parse(args)
    let rendered = try BlendGenerator.generate(opts, resources: BlendLibrary.resourceRoot())
    let result = try XCTUnwrap(rendered.first)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
    return (result.name, try XCTUnwrap(object["output"] as? [String: Any]))
  }

  func testUniversalStockResponseAndLimiterVariants() throws {
    let args = ["--tight-kick", "--compute", "cpu", "--universal"]
    let stock = try design(args)
    let file = try BlendLibrary.resourceRoot().appendingPathComponent("presets/\(stock.name).json")
    let saved = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: NSDictionary])
    XCTAssertEqual(stock.body as NSDictionary, saved["output"])
    let limited = try design(args + ["--limiter"])
    XCTAssertEqual(
      limited.body["plugins_order"] as? [String],
      ["midside_equalizer#0", "limiter#0", "level_meter#0"])
    let originalEQ = try XCTUnwrap(stock.body["midside_equalizer#0"] as? [String: Any])
    let limitedEQ = try XCTUnwrap(limited.body["midside_equalizer#0"] as? [String: Any])
    for bank in ["mid", "side"] {
      XCTAssertEqual(originalEQ[bank] as? NSDictionary, limitedEQ[bank] as? NSDictionary)
    }
    let trim = try design(args + ["--no-limiter", "--level", "-2"])
    let trimmedEQ = try XCTUnwrap(trim.body["midside_equalizer#0"] as? [String: Any])
    XCTAssertEqual(
      try XCTUnwrap(trimmedEQ["input-gain"] as? Double),
      try XCTUnwrap(originalEQ["input-gain"] as? Double) - 2, accuracy: 1e-8)
    XCTAssertTrue(trim.name.contains("No Limiter"))
  }

  func testDeviceChainsAndAlternateGraphRate() throws {
    let laptop = try design(["--laptop-sharp", "--speakers", "laptop"])
    XCTAssertEqual(
      laptop.body["plugins_order"] as? [String],
      ["filter#0", "compressor#0", "equalizer#0", "limiter#0"])
    let binaural = try design(["--binaural"])
    XCTAssertNil(binaural.body["crossfeed#0"])
    let custom = try design([
      "--tight-kick", "--universal", "--ir-rate", "96000", "--compute", "cpu",
    ])
    XCTAssertTrue(custom.name.hasSuffix("[96000 Hz]"))
    XCTAssertEqual(
      custom.body["plugins_order"] as? [String], ["midside_equalizer#0", "level_meter#0"])
    let settings = try XCTUnwrap(custom.body["midside_equalizer#0"] as? [String: Any])
    let gain = try XCTUnwrap(settings["input-gain"] as? Double)
    let bound = try BlendDSP.headroom(
      [("midside_equalizer#0", settings)], rate: 96000, transients: true)
    XCTAssertLessThanOrEqual(20 * log10(bound) + gain, -0.99)
  }

  func testUnsupportedSwitchesFailBeforeGenerating() throws {
    for invalid in [
      ["--bass-profile", "tactile"],
      ["--tight-kick", "--speakers", "laptop", "--bass-profile", "combined"],
      ["--tight-kick", "--universal", "--bass-profile", "tactile", "--clear-mids"],
      ["--tight-kick", "--hp", "AirPods Max", "--no-limiter"], ["--atmos", "--surround"],
      ["--laptop-sharp", "--speakers", "desktop"], ["--tight-kick", "--ir-rate", "32000"],
    ] {
      XCTAssertThrowsError(try design(invalid), "\(invalid)")
    }
  }
}

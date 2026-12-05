// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import BlendCore

final class DSPTests: XCTestCase {
  private func inverseReference() throws -> ([Double], [Double]) {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let file = repo.appendingPathComponent("data/HpCF_Apple_AirPods_Max__Average.wav")
    let (rate, channels) = try BlendDSP.readWAV(file)
    let db = BlendDSP.tame(BlendDSP.magnitudeDB(channels[0], rate: rate))
    let mid = BlendDSP.frequencies.indices.filter {
      (500...2000).contains(BlendDSP.frequencies[$0])
    }
    let reference = mid.reduce(0) { $0 + db[$1] } / Double(mid.count)
    // From the original SciPy implementation and bundled acoustic measurement.
    XCTAssertEqual(reference, -5.06505516978215, accuracy: 1e-9)
    let window = BlendDSP.logWindow(10, 20, 15000, 21000)
    let target = db.indices.map { max(-6, min(6, reference - db[$0])) * window[$0] }
    return (target, try BlendDSP.minPhase(target))
  }
  func testInverseCorrectionFIRAndNativeFit() throws {
    let (target, fir) = try inverseReference()
    let expected = [
      1.1861135970804, -0.1998941862954, -0.3935997880409, 0.2478495474196, 0.2015764351954,
    ]
    for (actual, reference) in zip(fir, expected) {
      XCTAssertEqual(actual, reference, accuracy: 1e-9)
    }
    let zero = [Double](repeating: 0, count: fir.count)
    let eq = try BlendDSP.fitNativeEQ([fir, zero, zero, fir])
    XCTAssertEqual(eq.map(\.0), ["equalizer#0"])
    let cfg = eq[0].1
    let count = try XCTUnwrap(cfg["num-bands"] as? Int)
    let left = try XCTUnwrap(cfg["left"] as? [String: [String: Any]])
    XCTAssertEqual(cfg["split-channels"] as? Bool, false)
    var bank = [DSPBiquad]()
    for i in 0..<count {
      let b = try XCTUnwrap(left["band\(i)"])
      let kind = try XCTUnwrap(b["type"] as? String)
      let gain = try XCTUnwrap(b["gain"] as? Double)
      let hz = try XCTUnwrap(b["frequency"] as? Double)
      let q = try XCTUnwrap(b["q"] as? Double)
      bank.append(DSPBiquad(kind, hz, gain, q, 48000))
      for rate in [44100, 48000, 88200, 96000, 176400, 192000] {
        XCTAssertLessThan(DSPBiquad(kind, hz, gain, q, rate, playback: true).poleRadius, 1)
      }
    }
    let offset = try XCTUnwrap(cfg["output-gain"] as? Double)
    let samples = BlendDSP.geom(30, 15000, 512)
    let desired = BlendDSP.interpolate(BlendDSP.frequencies, target, at: samples)
    for (i, f) in samples.enumerated() {
      let db = bank.reduce(offset) { $0 + $1.db(at: f, rate: 48000) }
      XCTAssertEqual(db, desired[i], accuracy: 0.5)
    }
  }
  func testMinPhaseCUDAIfAvailable() throws {
    do { _ = try CUDAFFT(size: 64) } catch { throw XCTSkip("cuFFT unavailable: \(error)") }
    let (db, cpu) = try inverseReference()
    let gpu = try BlendDSP.minPhase(db, compute: "cuda")
    let difference = zip(cpu, gpu).reduce(0.0) { max($0, abs($1.0 - $1.1)) }
    XCTAssertLessThan(difference, 1e-9)
  }
  func testRoomTimesAndDryRoute() {
    var k = [[Double]](repeating: [Double](repeating: 0, count: 4960), count: 4)
    k[0][24] = 1
    k[3][24] = 1
    k[1][48] = 0.45
    k[2][48] = 0.45
    k[0][1024] = 0.08
    k[3][1024] = 0.07
    k[2][2000] = 0.02
    k[1][2020] = 0.035
    let wet = BlendDSP.spatialSettings(k, rate: 48000, room: true, surround: 0.5)
    XCTAssertEqual(wet.map(\.0), ["crossfeed#0", "delay#0", "delay#1"])
    guard wet.count == 3 else { return }
    XCTAssertEqual(wet[0].1["feed"] as? Double, 9)
    XCTAssertEqual(wet[1].1["time-l"] as? Double, 21.31)
    XCTAssertEqual(wet[1].1["wet-l"] as? Double, -22.76)
    XCTAssertEqual(wet[2].1["time-l"] as? Double, 41.65)
    XCTAssertEqual(wet[2].1["time-r"] as? Double, 42.06)
    XCTAssertEqual(
      BlendDSP.spatialSettings(k, rate: 48000, room: false, surround: 0.5).map(\.0), ["crossfeed#0"]
    )
  }
  func testNativeHeadroomAndCalibratedBass() throws {
    let band = NativeBand("Bell", 122, 14, 1.7)
    var eq = [BlendDSP.settings([band], [band], midSide: false, offset: 0, input: 0, instance: 0)]
    XCTAssertEqual(try BlendDSP.headroom(eq), pow(10, 14.0 / 20), accuracy: 0.02)
    XCTAssertGreaterThan(try BlendDSP.headroom(eq, transients: true), try BlendDSP.headroom(eq))
    XCTAssertGreaterThan(try BlendDSP.shapeHeadphoneBass(&eq), 0)
    XCTAssertEqual(try BlendDSP.shapeHeadphoneBass(&eq), 0)
  }
  func testProgrammeLoudnessReferenceAndLimiter() {
    var noise = ProgrammeNoise(seed: 1)
    XCTAssertEqual(noise.normal(), 0.345584192064786, accuracy: 1e-12)
    let pop = LevelCalibration.pop()
    XCTAssertEqual(LevelCalibration.loudness(pop), -7.034185252066473, accuracy: 1e-8)
    XCTAssertEqual(LevelCalibration.perceived(pop), -13.759225710554158, accuracy: 1e-8)
    let envelope = LevelCalibration.limit(
      LevelCalibration.peaks(pop), threshold: -1, look: 5, release: 20)
    XCTAssertEqual(LevelCalibration.meanReduction(envelope), 0.7862608717259167, accuracy: 1e-8)
  }

  func testIRSampleRateConversionPreservesImpulseEnergyAndDelay() {
    var x = [Double](repeating: 0, count: 4410)
    x[441] = 1
    let guarded = BlendDSP.to48(x, from: 44100)
    XCTAssertEqual(guarded.enumerated().max { $0.element < $1.element }?.offset, 576)
    XCTAssertEqual(guarded.reduce(0, +), 1, accuracy: 1e-5)
    let ordinary = BlendDSP.resampleIR(x, from: 44100, to: 48000)
    XCTAssertEqual(ordinary.count, 4800)
    XCTAssertEqual(ordinary.enumerated().max { $0.element < $1.element }?.offset, 480)
    XCTAssertEqual(ordinary.reduce(0, +), 1, accuracy: 1e-5)
  }
}

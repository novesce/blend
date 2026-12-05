// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Glibc

// Open the optional CUDA runtime and cuFFT only for a requested GPU design.
// FP64 complex transforms use an interleaved allocation owned by this plan.
private final class SharedLibrary {
  let handle: UnsafeMutableRawPointer
  init(_ names: [String]) throws {
    for name in names {
      if let h = dlopen(name, RTLD_NOW | RTLD_LOCAL) {
        handle = h
        return
      }
    }
    throw DSPError("Could not load \(names[0]) for CUDA processing")
  }
  func function<T>(_ name: String, _: T.Type) throws -> T {
    guard let address = dlsym(handle, name) else {
      throw DSPError("CUDA symbol \(name) unavailable")
    }
    return unsafeBitCast(address, to: T.self)
  }
  deinit { dlclose(handle) }
}

final class CUDAFFT {
  private typealias Allocate =
    @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>, Int) -> Int32
  private typealias Release = @convention(c) (UnsafeMutableRawPointer) -> Int32
  private typealias Copy =
    @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, Int, Int32) -> Int32
  private typealias Plan =
    @convention(c) (UnsafeMutablePointer<Int32>, Int32, Int32, Int32) -> Int32
  private typealias Execute =
    @convention(c) (Int32, UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int32) -> Int32
  private typealias Destroy = @convention(c) (Int32) -> Int32
  private let runtime: SharedLibrary, library: SharedLibrary
  private let copy: Copy, execute: Execute, release: Release, destroy: Destroy
  private let device: UnsafeMutableRawPointer, plan: Int32, size: Int
  init(size: Int) throws {
    func paths(_ lib: String, _ majors: [Int]) -> [String] {
      let names = [lib + ".so"] + majors.map { "\(lib).so.\($0)" }
      return names + names.map { "/opt/cuda/lib64/" + $0 }
    }
    runtime = try SharedLibrary(paths("libcudart", [13, 12, 11]))
    library = try SharedLibrary(paths("libcufft", [12, 11, 10]))
    let allocate = try runtime.function("cudaMalloc", Allocate.self)
    release = try runtime.function("cudaFree", Release.self)
    copy = try runtime.function("cudaMemcpy", Copy.self)
    let makePlan = try library.function("cufftPlan1d", Plan.self)
    execute = try library.function("cufftExecZ2Z", Execute.self)
    destroy = try library.function("cufftDestroy", Destroy.self)
    var p: Int32 = 0
    var d: UnsafeMutableRawPointer?
    let status = makePlan(&p, Int32(size), 0x69, 1)
    guard status == 0 else { throw DSPError("cuFFT FP64 plan failed (status \(status))") }
    let allocation = allocate(&d, size * 16)
    guard allocation == 0, let d else {
      _ = destroy(p)
      throw DSPError("CUDA allocation failed (status \(allocation))")
    }
    plan = p
    device = d
    self.size = size
  }
  func transform(_ x: inout [FFTValue], inverse: Bool) throws {
    guard x.count == size else { throw DSPError("Incompatible CUDA FFT plan") }
    var packed = [Double](repeating: 0, count: size * 2)
    for k in x.indices {
      packed[2 * k] = x[k].r
      packed[2 * k + 1] = x[k].i
    }
    let status = packed.withUnsafeMutableBytes { buffer -> Int32 in
      let ptr = buffer.baseAddress!
      var result = copy(device, ptr, buffer.count, 1)
      if result == 0 { result = execute(plan, device, device, inverse ? 1 : -1) }
      if result == 0 { result = copy(ptr, device, buffer.count, 2) }
      return result
    }
    guard status == 0 else {
      throw DSPError("CUDA FFT or memory transfer failed (status \(status))")
    }
    let factor = inverse ? 1 / Double(size) : 1
    for k in x.indices { x[k] = FFTValue(packed[2 * k] * factor, packed[2 * k + 1] * factor) }
  }
  deinit {
    _ = destroy(plan)
    _ = release(device)
  }
}

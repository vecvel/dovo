// OWNER: NAT-SIMD
//
// The switch between Dovo's own SIMD kernels (Classes/Native/Simd, C with NEON intrinsics) and the
// Swift implementations they reproduce exactly. The decoders call the kernels while `enabled` is
// set; the Swift code stays as the reference the kernel checks in tool/native_codecs compare with.

enum NativeSimd {
  /// Kernels on (the default) or the Swift reference paths. Set before decoding starts.
  nonisolated(unsafe) static var enabled = true
}

extension UnsafeMutablePointer {
  /// The same address as samples of another width (a kernel's view of a generic sample buffer).
  @inline(__always) func samples<T>(_: T.Type) -> UnsafeMutablePointer<T> {
    UnsafeMutableRawPointer(self).assumingMemoryBound(to: T.self)
  }
}

extension UnsafePointer {
  @inline(__always) func samples<T>(_: T.Type) -> UnsafePointer<T> {
    UnsafeRawPointer(self).assumingMemoryBound(to: T.self)
  }
}

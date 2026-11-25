// OWNER: NAT-SIMD
//
// The switch between Dovo's own SIMD kernels (Classes/Native/Simd, C with NEON intrinsics) and the
// Swift implementations they reproduce exactly. The decoders call the kernels while `enabled` is
// set; the Swift code stays as the reference the kernel checks in tool/native_codecs compare with.

enum NativeSimd {
  /// Kernels on (the default) or the Swift reference paths. Set before decoding starts.
  nonisolated(unsafe) static var enabled = true
}

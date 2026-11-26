// OWNER: NAT-07
//
// Codec ids the readers already hand out whose decoders come later (docs/v1.2/player/NATIVE_ENGINE.md,
// codec ids). NativeFormats / NativeVideoDecoders don't know them yet, so the probe leaves such a
// track out (a file with nothing else playable is refused) and the track list can say why. When a
// decoder lands it registers the id where every decoder does; the entry here then goes.

enum CodecPlaceholders {
  /// Id → what it is, for the track list and the harness.
  static let awaiting: [String: String] = [
    // Speech codecs from 3GP / 3G2 (and raw .amr / .awb).
    "A_AMR/NB": "AMR-NB", "A_AMR/WB": "AMR-WB", "A_EVRC": "EVRC", "A_EVRC/B": "EVRC-B", "A_QCELP": "QCELP", "A_SMV": "SMV",
    // MXF and raw stream essence.
    "V_JPEG2000": "JPEG 2000", "V_QUICKTIME/AVdn": "VC-3 / DNxHD", "V_DV": "DV", "V_VC1": "VC-1 (MXF)",
    "V_UNCOMPRESSED": "uncompressed", "V_UNCOMPRESSED/Y4M": "YUV4MPEG", "V_VVC": "VVC / H.266", "A_MLP": "MLP",
    "A_MS/ACM/0006": "A-law", "A_PCM/INT/S8": "8-bit signed PCM",
  ]

  /// The name of a placeholder id, or nil.
  static func name(_ codecId: String) -> String? { awaiting[codecId] }
}

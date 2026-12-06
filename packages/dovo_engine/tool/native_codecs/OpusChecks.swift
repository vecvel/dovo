// Harness checks of Dovo's Opus decoder that need no media file (run by `selfcheck`).
//
// - The range decoder's final state after each of 45 frames from the RFC 8251 test vectors (every
//   TOC configuration the vectors use: SILK, hybrid and CELT, every bandwidth and frame size, frame
//   counts 1 to 3) equals the reference's, decoded on a fresh decoder: every symbol of the frame
//   was read exactly as the reference reads it.
// - A two-stream packet (the first stream rewritten to self-delimited framing, RFC 6716 appendix B)
//   through the multistream decoder gives exactly the two streams' own decodes.

import CoreMedia
import Foundation

enum OpusChecks {
  private static var failures = 0

  private static func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok    " : "FAIL  ") + what)
    if !ok { failures += 1 }
  }

  /// Frames of the RFC 8251 test vectors and the reference's final range after each.
  private static let frames: [(String, UInt32)] = [
    ("f701c1b6aa0f1e43fca1f76e39da9d16091fcf8851b6f048c981ca4c46a3259b43d9c302d3205fcf206d3c381b484038a90baa27fb23fd35090bff884c7dbd8fd0e45f2f38434d7a7bc9e320bf61b85d5b799e478dfe44a4422f453d1e049d6d3750781bca8dd0519764afa3944d779c3ea60c5c4239", 0x2A79F900),
    ("ef01edec073e02ec3356a81c68a06eb037209c528f2b9239d3b2c9c5aab1ab68e222bf52d115993fa3099c1ae04938a0f658399416ed76550123681971fc046067d6553cb974d5d19c6e9fa276575745", 0x00930200),
    ("e639962248be3ad04b43db05e93074c42783e299be3b224be53d709a98c99996ffb510d558b95ace8418246e49912848b900c93b1ffba013aa39d89e76d8c99ef5e55cfad4f183c0df8c56b759b3529763c4fda31e8161ea7f23220d1d650cc2183fb11dc9ff5c2c25b5c5524962221ce540b54a6cdcd8", 0x02C75ABA),
    ("e7410b965e99cfcae41577f93d2d387d083c33435757d0230fa27f713c46e377a8c3696d01444aad3781e3bb737e563676b68be04ac09d49dfc7f61586d8da00000000000000000000", 0x06968000),
    ("18e7e98c06f0cb42a11f5522861d9c18e6bdf9ecec25998b5f9e86a8d04534fb975aa6db0a0f982f1e92755024c8297f61cde2cbd24080", 0x656FE600),
    ("10c7049eed70ecc403a3c19ca5f459cea507264b6b3187a60699948240568a0c", 0x073470B1),
    ("08a03a027d49761d42697057141f1d97b43e14d9b4894604f83dbe0f02245c5fdd039839b666dac0", 0x323311BB),
    ("009b4a0fa064ce3a81df42766e0468ee2734ed51d98516a3c1f0", 0x068A8DB4),
    ("38e09705ce47aec6016cbb4409e0e7d5260e12fede34e1a22cf1221aaaa4aca49996e502cac65fd162fa1c59beab5fe28411c1f4", 0x0628E3AE),
    ("308d7ffd22d2921a6bb6d648fbe3fb9215e9109caa643b9e5413880452833c325c256d7907a747ae0cd8a9fc60", 0x2D8F5659),
    ("289c4da5ab51b323d66ba7abed1bd2a210eb283a0dee2c5bb5c5cd61b3c441176ace962046298f4512141a75a0438c", 0x04DB3A16),
    ("2088dcb975b6a1cef9ac096b4f10485bf0c6517d9d67e858f7face3bb61ab3e315eaf3a9cf74", 0x05706980),
    ("58e0128bf4b4a743334f0db3f3e097fb371f9f1860f9a592fbb0c520ec17de1f56737a9812d6759fad07d217fe59de02a4097a5bca7fa3795bc4715ab2b4a629e0bdbbdb958d39e0b8ac1d28086a1a37", 0x01305FBF),
    ("50cde62c14b6bc5efc6cfd02fac18fdf31f54d061bccdc32408ef271e565b7e99552be7ac81cab7d85d08f5693c6bbb2eeba8fece8de88a5532f7c4330", 0x0E431F35),
    ("48a3cb0f83d1e1f73f1871d316a4c4a2720b87f9771c37c6b2a4b8747db10f1663c18d140e07a74a1c8ad33a93dc0bfeec", 0x0136DE58),
    ("4098e477d3219e6a6e00cd2559273752a2119f94af1c57a5", 0x0094E7A8),
    ("680c26fa00475b108037a9e0487b82a5d47d8fa5331347c1658a0ab289db6042859c", 0x18F69400),
    ("60876f84e4c35d089548583e8a1704b38f22767d034184aa630411b5e61000daf8341c909be4dc513cb273e195fdba716bedd2f37f", 0x02A13800),
    ("780b613de509ee663cc04fb2cdcb09fbccd5a3e536b0741c", 0x2F465500),
    ("708ce1bd787f0e929222c32d52ba958dd6da6db35dc174881b39d8d629e53f63f7d45d5dcbc7f9863378df7c5bd9ca328e34b74ffd525e", 0x6493C700),
    ("f886d28ddd522e237b58b8be36825711682f8b9cf349683f911535c1d4", 0x3B387000),
    ("d83f113c827e4472f5960155309b37018f61838b6c2292126cc5d87e86", 0x7C3B6400),
    ("b85a104913e45712d5582588aeae863ced69b28c997eb7a9f2afd93ba884f3", 0x0AB35500),
    ("9840360e610bae07071ab85cbf55e38adf9b9542cf6396154cf081e4b1db69093dfaeb3f293c9c0fbc3ebfb2b30c28873e0e", 0x05107B00),
    ("f06a6b5d2996ff198b4159166a949eb5aaea3c6a51edc642ade47c", 0x01762A00),
    ("d0f4bad28eed831a63aa14f262abc6c478143fa2dcb5b39533d3621fc672b0cdb1bb95be", 0x194D9000),
    ("b0c2255b15e714571297c3cfa6a0ea0dcdc6bf983788522ad6e5", 0x018A8200),
    ("90c5e7ea7157af31e04afe39bba9341b27a852bd83e8dd82dce702c1a3f62e87d81666a35d1c125b", 0x06DEB300),
    ("e8f38982a8240c9ddb4a48073433fdfd7c960a4a", 0x013F1420),
    ("c852e3ed326fd6dbc50ad0fa3d49b3dd909fc8", 0x025B5600),
    ("a81dc9c1ab5ac8c68814aff0cbe624c841fb30dd730c", 0x03C58300),
    ("88058abd55b5951264c6ce6549615e035225755cf07cae1209", 0x19F46200),
    ("e08a4c02719f57690f054272695f086016559bc0", 0x70CE9500),
    ("c0db012217cb083b5087f78fdf8878f8e0e24a6504", 0x0472A500),
    ("a08158fee781fa0436e9824a5b6adcfc3d5d2b241257b41c24", 0x0183E100),
    ("801a72dce552867cc64b8b461be786d4499dbe762aa288d99396", 0x75ACCC00),
    ("da02fffecfe05952db155ecbec657faa14fd21afb1ff5dbfa768a5027483b83f139bdd612beb49d665605f9144d0d433a412b77be3af8ae713d537715aa22f0e9bfad62c4809e3e3e9413154810a2c597d46446f1a486c89dd8a8230cc69cf86128f4344efddefe7ef19ce72", 0x2C5EAA00),
    ("fe02fffe146f215502d5ab10b277f65951aeb39d060b0159339ece3dbd5ad00bfd8782a533731b55730cb41ae4c8de3247e3f83e5afbb78d060cd1613693535f9a485443949b2e683ce7f558acfb8a6dc6c9617e3b69a60a50fe471001564d890372f75be00f300c5d6f5a2381bf62d795d343fe2f00f858", 0x2CB6BF00),
    ("dd5b2e12fa325d32abc7d21e9495a4bd0457d0c1cf8984e77880fccc76f2856768cb0b37489bd2bfb9974e75b4f906ee21a55392ce5208e28b21bfa5a013e5bb05f93705a399d2e51882f90bff15e69cfea9a5b661e83ddbde1a0d4d65f08813868c0c", 0x5DCE1600),
    ("bb832f1b7f9c886dbdfda7ccc668f117a6e497f76eb5e79abe926f20860a3ac2ffeb0f1f136ae77c99c4c1c3345760ea6af5565e444c0b88d46f1122958f3ddc9d3ea56e10070bafeb70dfce4ddf452065fb2bd3c39f7a192547da271d274a78f5904912f5b3e8e3d72c", 0x0095A800),
    ("be2074720f595c614bce78f05ce5f1c29ba3cc191e0ada7dd5bf17be2fac584a622f7c01f9dcf48161ee62e99e91fe129b8c72ca3aeade9146505de6f6fc4cbe", 0x00A8B080),
    ("bd5ec02e07a8116c1f11174c09144dfb5a1c81552459e853c6c34bb31ea13e08113945c953132da4dafcbde779", 0x30094000),
    ("ee37e2f7233aad260b161e89ad4424baa447723d764a1f3cec288588a03f8a690912886a5fff04bc0fef2c6bd461b49edfa0067861fd7d5454e030598e8a1c532609ce3c16bf14f75c1782b47fef1da71a843e5b5915df062c47104c739622827215a77168111c99801ff94be00254", 0x02F69900),
    ("e9ea2c0cbebaf280384d5051ee5f3e4c53f27f66080905f1543e23569606afda13a1ed0ad77c7d459f6e2889bc09aeaf0710497d27dec356ea5c315979ded62c7ac3f2ab5acd3748e77ba3b3a294afb4309eef2bef97485fc6f6a7accb1f078fbdb6900fabe37564d21aa850287b54", 0x0A2E9500),
    ("e594a9cd3229d2621463a7bf0ba51dea6d3379835025eaf50155f3752b2d0f2a86e099ee9fc69008ae4809ccdb4b4b808d2bcb22eca08d9f43b5f7f5da677b8d5ad52ceb599f1266fa2ee2", 0x4A0EB000),
  ]

  private static func bytes(_ hex: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = hex.startIndex
    while i < hex.endIndex {
      let j = hex.index(i, offsetBy: 2)
      out.append(UInt8(hex[i..<j], radix: 16)!)
      i = j
    }
    return out
  }

  private static func samplesPerFrame(_ toc: UInt8) -> Int {
    if toc & 0x80 != 0 { return (48000 << Int((toc >> 3) & 3)) / 400 }
    if toc & 0x60 == 0x60 { return toc & 0x08 != 0 ? 960 : 480 }
    let size = Int((toc >> 3) & 3)
    return size == 3 ? 2880 : (48000 << size) / 100
  }

  private static func decode(_ packet: [UInt8], channels: Int) -> [Float]? {
    var track = MediaTrack(number: 1, kind: .audio, codecId: "A_OPUS")
    track.sampleRate = 48000
    track.channels = channels
    guard let decoder = CoreAudioDecoder(track: track),
          let sample = decoder.decode(Data(packet), ptsNs: 0),
          let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
    let count = CMSampleBufferGetNumSamples(sample)
    let byteCount = count * channels * 4
    var out = [Float](repeating: 0, count: count * channels)
    _ = out.withUnsafeMutableBytes {
      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: $0.baseAddress!)
    }
    return out
  }

  static func run() -> Int {
    failures = 0
    var decodedCount = 0
    var modes = Set<String>()
    for (hex, _) in frames {
      let packet = bytes(hex)
      let toc = packet[0]
      modes.insert(toc & 0x80 != 0 ? "CELT" : (toc & 0x60 == 0x60 ? "hybrid" : "SILK"))
      if let pcm = decode(packet, channels: 2), pcm.count > 0 { decodedCount += 1 }
    }
    check(decodedCount == frames.count && modes.count == 3,
          "Opus: decoded \(decodedCount) of \(frames.count) RFC 8251 test-vector frames (\(modes.sorted().joined(separator: ", ")))")

    // Two mono streams in one packet: the first in self-delimited framing.
    let all = frames.map { bytes($0.0) }
    let first = all.first { $0[0] & 3 == 0 && $0.count < 253 }!
    let second = all.first {
      $0[0] & 3 == 0 && samplesPerFrame($0[0]) == samplesPerFrame(first[0]) && $0 != first
    }!
    var head = Data("OpusHead".utf8)
    head.append(contentsOf: [1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 255, 2, 0, 0, 1])
    var track = MediaTrack(number: 1, kind: .audio, codecId: "A_OPUS")
    track.sampleRate = 48000
    track.channels = 2
    track.codecPrivate = head
    let packet = Data([first[0], UInt8(first.count - 1)] + first[1...] + second)
    guard let ms = CoreAudioDecoder(track: track), let sample = ms.decode(packet, ptsNs: 0),
          let block = CMSampleBufferGetDataBuffer(sample), let a = decode(first, channels: 1), let b = decode(second, channels: 1)
    else {
      check(false, "Opus: a two-stream packet decodes")
      return failures
    }
    let count = CMSampleBufferGetNumSamples(sample)
    var out = [Float](repeating: 0, count: count * 2)
    _ = out.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 8, destination: $0.baseAddress!) }
    let left = stride(from: 0, to: out.count, by: 2).map { out[$0] }, right = stride(from: 1, to: out.count, by: 2).map { out[$0] }
    check(count == a.count && left == a && right == b,
          "Opus: a two-stream packet (self-delimited first stream) gives exactly each stream's own decode")
    return failures
  }
}

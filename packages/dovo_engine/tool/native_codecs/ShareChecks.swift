// Harness checks of Share on Wi-Fi that need no media file (run by `selfcheck`).
//
// - dovo_crc32 gives the standard check value and the same CRC in pieces as in one go.
// - The streamed zip of a set (duplicate, empty and non-ASCII names) is exactly as long as it says,
//   any byte range of it equals the same bytes of the whole, and `unzip -t` finds every entry with
//   its CRC right; a 4 GiB+ (sparse) file gets zip64 sizes in its local and central records.
// - The server on this Mac (when it has a local network address): a browser session, the items'
//   JSON, a file with a byte range, If-Range against a stale validator, `?dl=1` naming the file, a
//   preview, and the zip whole and from the middle.

import CoreGraphics
import Foundation
import ImageIO

enum ShareChecks {
  private static var failures = 0

  private static func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok    " : "FAIL  ") + what)
    if !ok { failures += 1 }
  }

  /// A share item for [url], its kind told by the extension (the harness's `shareserve`).
  static func item(_ url: URL) -> NativeShareServer.Item {
    let ext = url.pathExtension.lowercased()
    let kind: NativeShareServer.Item.Kind = NativeShareServer.webImages.contains(ext) || ["heic", "heif", "tif", "tiff", "dng"].contains(ext)
      ? .photo
      : ["pdf", "txt", "md", "csv", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "epub", "zip", "rtf", "html", "json"].contains(ext)
        ? .document : .video
    return NativeShareServer.Item(fileURL: url, kind: kind)
  }

  static func run() -> Int {
    failures = 0
    crc()
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dovo-sharecheck-\(getpid())")
    try? FileManager.default.createDirectory(at: dir.appendingPathComponent("b"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var random = [UInt8](repeating: 0, count: 3_000_001)
    for i in random.indices { random[i] = UInt8(truncatingIfNeeded: i &* 2_654_435_761 >> 13) }
    let files: [(String, Data)] = [
      ("a.txt", Data("hello, share\n".utf8)), ("b/a.txt", Data("second a\n".utf8)), ("empty.bin", Data()),
      ("photo été.jpg", Data(random)),
    ]
    for (name, data) in files { try? data.write(to: dir.appendingPathComponent(name)) }
    // The names as the app passes them (the file system may hand back decomposed names).
    let named = files.map { (dir.appendingPathComponent($0.0), ($0.0 as NSString).lastPathComponent) }
    zip(named, dir)
    zip64(dir)
    server(named, dir)
    return failures
  }

  private static func crc() {
    let check9 = Data("123456789".utf8).withUnsafeBytes { dovo_crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, 9) }
    check(check9 == 0xCBF4_3926, "crc32 check value")
    let data = (0..<100_003).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
    let whole = data.withUnsafeBufferPointer { dovo_crc32(0, $0.baseAddress, $0.count) }
    let pieces = data.withUnsafeBufferPointer { p -> UInt32 in
      let a = dovo_crc32(0, p.baseAddress, 777)
      return dovo_crc32(a, p.baseAddress! + 777, p.count - 777)
    }
    check(whole == pieces, "crc32 in pieces equals crc32 in one go")
  }

  private static func readAll(_ zip: NativeShareZip, from: UInt64, to: UInt64) -> Data {
    let read = zip.reader(from: from, to: to, chunk: 65_536)
    var out = Data()
    while let piece = read() { out.append(piece) }
    return out
  }

  private static func zip(_ files: [(URL, String)], _ dir: URL) {
    let archive = NativeShareZip(files: files.map { (url: $0.0, name: $0.1) })
    let whole = readAll(archive, from: 0, to: archive.length - 1)
    check(UInt64(whole.count) == archive.length, "zip is as long as its Content-Length (\(archive.length))")
    let from = archive.length / 3, to = archive.length - 100
    check(readAll(archive, from: from, to: to) == whole.subdata(in: Int(from)..<Int(to + 1)), "zip byte range equals the whole's bytes")
    let path = dir.appendingPathComponent("set.zip")
    try? whole.write(to: path)
    let test = run("/usr/bin/unzip", ["-t", path.path])
    check(test.status == 0 && test.output.contains("No errors detected"), "unzip -t passes")
    let names = run("/usr/bin/zipinfo", ["-1", path.path]).output.split(separator: "\n").map(String.init)
    // zipinfo prints non-ASCII bytes as "?": the UTF-8 name is checked in the archive's bytes.
    check(names.prefix(3) == ["a.txt", "a (2).txt", "empty.bin"] && names.count == 4
            && whole.range(of: Data("photo été.jpg".utf8)) != nil, "zip names are unique and UTF-8")
  }

  private static func zip64(_ dir: URL) {
    let big = dir.appendingPathComponent("big.bin")
    FileManager.default.createFile(atPath: big.path, contents: nil)
    guard let handle = try? FileHandle(forWritingTo: big) else { return check(false, "sparse file") }
    try? handle.truncate(atOffset: 0x1_0000_1000)
    try? handle.close()
    let small = dir.appendingPathComponent("a.txt")
    let archive = NativeShareZip(files: [(big, "big.bin"), (small, "after.txt")])
    let first = archive.entries[0], second = archive.entries[1]
    let header = readAll(archive, from: 0, to: first.headerLength - 1)
    let sizes = header.subdata(in: 18..<26)
    check(sizes == Data(repeating: 0xFF, count: 8) && header.count == 30 + 7 + 20, "zip64 local header for a 4 GiB+ file")
    let directoryStart = second.offset + second.headerLength + second.size
    let tail = readAll(archive, from: directoryStart, to: archive.length - 1)
    check(tail.range(of: Data([0x50, 0x4B, 0x06, 0x06])) != nil, "zip64 end record when the directory starts past 4 GiB")
    check(tail.suffix(22).prefix(4) == Data([0x50, 0x4B, 0x05, 0x06]), "classic end record last")
  }

  // MARK: - The server

  private static func server(_ files: [(URL, String)], _ dir: URL) {
    // A real photo as the fifth item (previews).
    let picture = dir.appendingPathComponent("real.jpg")
    if let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
      context.setFillColor(CGColor(red: 0.7, green: 0.1, blue: 0.1, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
      if let image = context.makeImage(),
         let out = CGImageDestinationCreateWithURL(picture as CFURL, "public.jpeg" as CFString, 1, nil) {
        CGImageDestinationAddImage(out, image, nil)
        CGImageDestinationFinalize(out)
      }
    }
    let all = files + [(picture, "real.jpg")]
    let urls = all.map(\.0)
    let items = all.map { NativeShareServer.Item(fileURL: $0.0, name: $0.1, kind: item($0.0).kind) }
    let server = NativeShareServer(content: .init(title: "Harness set", items: items), hostName: "Harness")
    var link: URL?
    var started = false
    server.start { link = $0; started = true }
    spin { started }
    guard let link else { return print("skip  share server (no local network address)") }
    defer { server.stop() }
    guard let session = json(post(link.appendingPathComponent("session"), ["name": "Check"])),
          let token = session["token"] as? String else { return check(false, "browser session") }
    let base = URL(string: link.absoluteString.replacingOccurrences(of: "/\(link.lastPathComponent)/", with: "/\(token)/"))!
    guard let info = json(get(base.appendingPathComponent("info")).body), let list = info["items"] as? [[String: Any]]
    else { return check(false, "info") }
    check(list.count == 5 && info["kind"] as? String == "set" && info["watch"] as? Bool == false, "info lists the set")
    let photo = list[3]
    check(photo["kind"] as? String == "photo" && photo["show"] as? String == photo["file"] as? String, "a JPEG shows as it is")
    let file = photo["file"] as? String ?? ""
    let ranged = get(URL(string: file, relativeTo: base)!, ["Range": "bytes=100-199"])
    check(ranged.status == 206 && ranged.body == (try? Data(contentsOf: urls[3]))?.subdata(in: 100..<200), "file byte range")
    let etag = ranged.headers["Etag"] ?? ranged.headers["ETag"] ?? ""
    let resumed = get(URL(string: file, relativeTo: base)!, ["Range": "bytes=2999990-", "If-Range": etag])
    check(resumed.status == 206 && resumed.body.count == 11, "resume with a matching If-Range")
    let stale = get(URL(string: file, relativeTo: base)!, ["Range": "bytes=10-", "If-Range": "\"stale\""])
    check(stale.status == 200 && stale.body.count == 3_000_001, "a stale If-Range gets the whole file")
    let saved = get(URL(string: file + "?dl=1", relativeTo: base)!, ["Range": "bytes=0-0"])
    check((saved.headers["Content-Disposition"] ?? "").contains("filename*=UTF-8''photo%20%C3%A9t%C3%A9.jpg"), "?dl=1 names the file")
    let noise = get(URL(string: photo["thumb"] as? String ?? "", relativeTo: base)!)
    check(noise.status == 404, "no preview for a file that isn't a picture")
    let real = list[4]
    let preview = get(URL(string: real["thumb"] as? String ?? "", relativeTo: base)!)
    let large = get(URL(string: "p/4.jpg", relativeTo: base)!)
    check(preview.status == 200 && preview.body.starts(with: [0xFF, 0xD8]) && large.status == 200, "a photo's preview and large JPEG")
    let text = get(URL(string: list[0]["show"] as? String ?? "", relativeTo: base)!)
    check(text.status == 200 && (text.headers["Content-Type"] ?? "").hasPrefix("text/plain"), "a text document shows in the page")
    let zipPath = info["zip"] as? String ?? ""
    let whole = get(URL(string: zipPath, relativeTo: base)!)
    let tailRange = get(URL(string: zipPath, relativeTo: base)!, ["Range": "bytes=1000000-"])
    check(whole.status == 200 && tailRange.status == 206 && tailRange.body == whole.body.subdata(in: 1_000_000..<whole.body.count),
          "zip whole and from the middle")
    let forbidden = get(URL(string: "../\(String(repeating: "0", count: 32))/info", relativeTo: base)!)
    check(forbidden.status == 403, "an unknown token is refused")

    // Sticky link identity: starting a second server for identical items reuses the link token.
    server.stop()
    let secondServer = NativeShareServer(content: .init(title: "Harness set", items: items), hostName: "Harness")
    var secondLink: URL?
    var secondStarted = false
    secondServer.start { secondLink = $0; secondStarted = true }
    spin { secondStarted }
    if let secondLink {
      defer { secondServer.stop() }
      check(secondLink.pathComponents == link.pathComponents, "sticky share reuses path token")
    }

    // Watch Together gating: explicit watchTogether=true sets info.watch=true, and setWatchTogether(false) clears it.
    let videoItem = NativeShareServer.Item(fileURL: urls[0], name: "clip.mp4", kind: .video, durationMs: 12_000)
    let watchServer = NativeShareServer(
      content: .init(title: "Watch test", items: [videoItem], watchTogether: true),
      hostName: "Harness"
    )
    var watchLink: URL?
    var watchStarted = false
    watchServer.start { watchLink = $0; watchStarted = true }
    spin { watchStarted }
    if let watchLink,
       let watchSession = json(post(watchLink.appendingPathComponent("session"), ["name": "Check"])),
       let watchToken = watchSession["token"] as? String {
      defer { watchServer.stop() }
      let watchBase = URL(string: watchLink.absoluteString.replacingOccurrences(of: "/\(watchLink.lastPathComponent)/", with: "/\(watchToken)/"))!
      let onInfo = json(get(watchBase.appendingPathComponent("info")).body)
      check(onInfo?["watch"] as? Bool == true, "watchTogether=true sets info.watch=true")
      watchServer.setWatchTogether(false)
      let offInfo = json(get(watchBase.appendingPathComponent("info")).body)
      check(offInfo?["watch"] as? Bool == false, "setWatchTogether(false) updates info.watch=false")
    } else {
      watchServer.stop()
      check(false, "watchTogether session")
    }
  }

  /// Runs the main run loop (the server answers its start there) until [condition] or 5 s.
  private static func spin(_ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
  }

  private static let urlSession = URLSession(configuration: .ephemeral)

  private static func get(_ url: URL, _ headers: [String: String] = [:]) -> (status: Int, headers: [String: String], body: Data) {
    var request = URLRequest(url: url.absoluteURL)
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    return fetch(request)
  }

  private static func post(_ url: URL, _ body: [String: Any]) -> Data {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    return fetch(request).body
  }

  private static func fetch(_ request: URLRequest) -> (status: Int, headers: [String: String], body: Data) {
    var result: (Int, [String: String], Data) = (0, [:], Data())
    var done = false
    urlSession.dataTask(with: request) { data, response, _ in
      let http = response as? HTTPURLResponse
      result = (http?.statusCode ?? 0, (http?.allHeaderFields as? [String: String]) ?? [:], data ?? Data())
      done = true
    }.resume()
    spin { done }
    return result
  }

  private static func json(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private static func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    guard (try? process.run()) != nil else { return (-1, "") }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: output, as: UTF8.self))
  }
}

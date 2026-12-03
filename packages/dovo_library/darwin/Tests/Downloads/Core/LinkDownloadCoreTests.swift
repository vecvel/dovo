// OWNER: LNK-02
//
// XCTests of the link downloads' core (docs/v1.2/player/LINK_VIDEOS.md) against a local HTTP
// server (`python3 -m http.server`, started by Tests/Downloads/run_xctests.sh, which passes its
// address in DOVO_TEST_BASE_URL). They run on the simulator: a download lands at its destination with
// progress, a 404 and an unreachable server fail without leaving a file, a cancel reports
// cancelled, and HEAD reads the size.

import XCTest
@testable import DovoDownloadsCore

final class LinkDownloadCoreTests: XCTestCase {
  private var work: URL!
  private var events: [LinkDownloadEvent] = []
  private let lock = NSLock()
  private var core: LinkDownloadCore!

  private var baseURL: URL {
    get throws {
      guard let raw = ProcessInfo.processInfo.environment["DOVO_TEST_BASE_URL"], let url = URL(string: raw) else {
        throw XCTSkip("DOVO_TEST_BASE_URL is not set (run Tests/run_xctests.sh)")
      }
      return url
    }
  }

  override func setUpWithError() throws {
    work = FileManager.default.temporaryDirectory.appendingPathComponent("dovo_downloads_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    events = []
    core = LinkDownloadCore(
      configuration: .ephemeral,
      resumeDirectory: work.appendingPathComponent("resume", isDirectory: true)
    ) { [weak self] event in
      guard let self = self else { return }
      self.lock.lock()
      self.events.append(event)
      self.lock.unlock()
    }
  }

  override func tearDownWithError() throws {
    core.invalidate()
    try? FileManager.default.removeItem(at: work)
  }

  private func waitForTerminal(_ id: String, timeout: TimeInterval = 30) -> LinkDownloadEvent? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      lock.lock()
      let hit = events.first { $0.id == id && $0.isTerminal }
      lock.unlock()
      if let hit = hit { return hit }
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return nil
  }

  private func progress(of id: String) -> [LinkDownloadEvent] {
    lock.lock()
    defer { lock.unlock() }
    return events.filter { if case .progress(let pid, _, _) = $0 { return pid == id } else { return false } }
  }

  func testDownloadsIntoTheDestinationWithProgress() throws {
    let url = try baseURL.appendingPathComponent("clip.mp4")
    let dest = work.appendingPathComponent("out/clip.mp4").path
    core.start(id: "a", url: url, destination: dest)
    let event = waitForTerminal("a")
    XCTAssertEqual(event, .done(id: "a", path: dest))
    let expected = Int64(ProcessInfo.processInfo.environment["DOVO_TEST_CLIP_SIZE"] ?? "") ?? -1
    let size = (try FileManager.default.attributesOfItem(atPath: dest)[.size] as? NSNumber)?.int64Value
    XCTAssertEqual(size, expected)
    let last = progress(of: "a").last
    if case .progress(_, let received, let total)? = last {
      XCTAssertEqual(received, expected)
      XCTAssertEqual(total, expected)
    } else {
      XCTFail("no progress event")
    }
    XCTAssertFalse(core.hasResumeData(id: "a"))
  }

  func testAServerErrorLeavesNothing() throws {
    let url = try baseURL.appendingPathComponent("missing.mp4")
    let dest = work.appendingPathComponent("out/missing.mp4").path
    core.start(id: "b", url: url, destination: dest)
    XCTAssertEqual(waitForTerminal("b"), .failed(id: "b", reason: "server", status: 404))
    XCTAssertFalse(FileManager.default.fileExists(atPath: dest))
  }

  func testAnUnreachableServerIsANetworkFailure() throws {
    let url = URL(string: "http://127.0.0.1:9/clip.mp4")!
    let dest = work.appendingPathComponent("out/none.mp4").path
    core.start(id: "c", url: url, destination: dest)
    XCTAssertEqual(waitForTerminal("c"), .failed(id: "c", reason: "network", status: 0))
    XCTAssertFalse(FileManager.default.fileExists(atPath: dest))
  }

  func testCancelReportsCancelledAndLeavesNothing() throws {
    let url = try baseURL.appendingPathComponent("big.mp4")
    let dest = work.appendingPathComponent("out/big.mp4").path
    let started = expectation(description: "started")
    core.start(id: "d", url: url, destination: dest) { started.fulfill() }
    wait(for: [started], timeout: 5)
    core.cancel(id: "d")
    XCTAssertEqual(waitForTerminal("d"), .cancelled(id: "d"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: dest))
    XCTAssertFalse(core.hasResumeData(id: "d"))
  }

  func testActiveListsARunningDownload() throws {
    let url = try baseURL.appendingPathComponent("big.mp4")
    let dest = work.appendingPathComponent("out/big2.mp4").path
    let started = expectation(description: "started")
    core.start(id: "e", url: url, destination: dest) { started.fulfill() }
    wait(for: [started], timeout: 5)
    let listed = expectation(description: "active")
    var ids: [String] = []
    core.active { found in
      ids = found
      listed.fulfill()
    }
    wait(for: [listed], timeout: 5)
    XCTAssertTrue(ids.contains("e"))
    core.cancel(id: "e")
    XCTAssertEqual(waitForTerminal("e"), .cancelled(id: "e"))
  }

  func testHeadReadsTheSize() throws {
    let url = try baseURL.appendingPathComponent("clip.mp4")
    let done = expectation(description: "head")
    var answer: [String: Any] = [:]
    LinkHead.fetch(url) { result in
      answer = result
      done.fulfill()
    }
    wait(for: [done], timeout: 15)
    XCTAssertEqual(answer["status"] as? Int, 200)
    let expected = Int64(ProcessInfo.processInfo.environment["DOVO_TEST_CLIP_SIZE"] ?? "") ?? -1
    XCTAssertEqual((answer["size"] as? NSNumber)?.int64Value, expected)
  }

  func testReasonCodes() {
    XCTAssertEqual(LinkDownloadCore.reason(for: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)), "network")
    XCTAssertEqual(LinkDownloadCore.reason(for: NSError(domain: NSURLErrorDomain, code: NSURLErrorAppTransportSecurityRequiresSecureConnection)), "insecure")
    XCTAssertEqual(LinkDownloadCore.reason(for: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotWriteToFile)), "disk")
    XCTAssertEqual(LinkDownloadCore.reason(for: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), "disk")
    XCTAssertEqual(LinkDownloadCore.reason(for: NSError(domain: "other", code: 1)), "unknown")
  }

  func testEventPayloads() {
    XCTAssertEqual(LinkDownloadEvent.progress(id: "x", received: 5, total: -1).payload["type"] as? String, "progress")
    XCTAssertEqual(LinkDownloadEvent.done(id: "x", path: "/p").payload["path"] as? String, "/p")
    XCTAssertEqual(LinkDownloadEvent.failed(id: "x", reason: "server", status: 500).payload["status"] as? Int, 500)
    XCTAssertEqual(LinkDownloadEvent.cancelled(id: "x").payload["type"] as? String, "cancelled")
    XCTAssertEqual(LinkTaskInfo.decode(LinkTaskInfo(id: "x", dest: "/d").encoded), LinkTaskInfo(id: "x", dest: "/d"))
  }
}

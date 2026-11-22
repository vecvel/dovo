// OWNER: AIS-24
//
// The font pick kind on iOS (AI_STUDIO_PLAN AIS-24, D-61): the UTType ids the document picker
// offers resolve on iOS to the `.ttf` / `.otf` system types (V-S8), the type list per kind (the
// existing kinds unchanged), the extension check, the copy of a picked font into
// `work/picks/<uuid>/<name>` (byte-identical, a temporary copy without a bookmark), the skip and
// failure rules, and a Photos font request being an invalid argument.
//
// Manual (no UI automation of the system picker): "Import font" on the simulator picks a `.ttf`
// from Files and the font library imports the copy.

import Flutter
import UniformTypeIdentifiers
import XCTest

@testable import danaview_editor_engine

final class FontPickTests: XCTestCase {
    private var fixture: RecordingEngineFixture!

    override func setUpWithError() throws {
        fixture = try RecordingEngineFixture()
    }

    override func tearDown() {
        fixture.remove()
    }

    // MARK: Type lists

    func testFontTypeIdentifiersResolveToTheTtfAndOtfSystemTypes() throws {
        let ttf = try XCTUnwrap(UTType("public.truetype-ttf-font"))
        let otf = try XCTUnwrap(UTType("public.opentype-font"))
        XCTAssertTrue(ttf.isDeclared)
        XCTAssertTrue(otf.isDeclared)
        XCTAssertTrue(ttf.conforms(to: .font))
        XCTAssertTrue(otf.conforms(to: .font))
        XCTAssertEqual(UTType(filenameExtension: "ttf"), ttf)
        XCTAssertEqual(UTType(filenameExtension: "otf"), otf)
        XCTAssertEqual(UTType(filenameExtension: "TTF"), ttf)
        XCTAssertEqual(MediaPicker.fontTypeIdentifiers, ["public.truetype-ttf-font", "public.opentype-font"])
        XCTAssertEqual(MediaPicker.fontTypes, [ttf, otf])
    }

    func testDocumentTypesOfferFontsOnlyForTheFontKind() {
        let fonts = MediaPicker.documentTypes([.font])
        XCTAssertEqual(fonts, MediaPicker.fontTypes)
        XCTAssertFalse(fonts.contains(.data), "no generic data: only fonts are offered")
        // Existing kinds are unchanged and never offer fonts.
        XCTAssertEqual(MediaPicker.documentTypes([.video]), [.movie])
        XCTAssertEqual(Set(MediaPicker.documentTypes([.video, .audio, .image])), [.movie, .audio, .image])
        XCTAssertTrue(MediaPicker.documentTypes([.lut]).contains(.data))
        XCTAssertTrue(MediaPicker.documentTypes([.subtitle]).contains(.data))
        for kinds: Set<MediaPickKindMsg> in [[.video], [.audio], [.image], [.lut], [.subtitle]] {
            XCTAssertTrue(Set(MediaPicker.documentTypes(kinds)).isDisjoint(with: MediaPicker.fontTypes), "\(kinds)")
        }
        let mixed = MediaPicker.documentTypes([.font, .lut])
        XCTAssertTrue(mixed.contains(.data))
        XCTAssertTrue(Set(MediaPicker.fontTypes).isSubset(of: Set(mixed)))
    }

    func testKindOfAcceptsOnlyTtfAndOtfWhenFontsAreRequested() {
        func kind(_ ext: String, _ kinds: Set<MediaPickKindMsg>) -> MediaPickKindMsg? {
            ItemProviderImport.kind(of: UTType(filenameExtension: ext), extension: ext, kinds: kinds)
        }
        XCTAssertEqual(ItemProviderImport.fontExtensions, ["ttf", "otf"])
        XCTAssertEqual(kind("ttf", [.font]), .font)
        XCTAssertEqual(kind("OTF", [.font]), .font)
        XCTAssertNil(kind("ttc", [.font]), "collections are not imported")
        XCTAssertNil(kind("woff2", [.font]))
        XCTAssertNil(kind("dfont", [.font]))
        XCTAssertNil(kind("ttf", [.video, .audio, .image, .lut, .subtitle]), "font kind not requested")
        // Existing kinds keep their classification with fonts requested too.
        let all: Set<MediaPickKindMsg> = [.video, .audio, .image, .lut, .subtitle, .font]
        XCTAssertEqual(kind("mov", all), .video)
        XCTAssertEqual(kind("m4a", all), .audio)
        XCTAssertEqual(kind("png", all), .image)
        XCTAssertEqual(kind("cube", all), .lut)
        XCTAssertEqual(kind("srt", all), .subtitle)
    }

    func testPhotosRefusesAFontOnlyRequest() {
        XCTAssertThrowsError(try MediaPicker.photosConfiguration(MediaPickRequestMsg(source: .photos, kinds: [.font], multiple: false)))
    }

    // MARK: Copies

    func testPickedFontsAreCopiedIntoWorkPicksAsTemporaryCopies() throws {
        let ttf = fixture.roots.base.appendingPathComponent("Files/Inter Regular.ttf")
        let otf = fixture.roots.base.appendingPathComponent("Files/Serif.OTF")
        let pdf = fixture.roots.base.appendingPathComponent("Files/manual.pdf")
        try writePatternFile(ttf, size: 4096)
        try writePatternFile(otf, size: 2048)
        try writePatternFile(pdf, size: 64)
        let items = try MediaPicker.filesResult([ttf, pdf, otf], kinds: [.font], picksDirectory: fixture.paths.workPicks).get()
        XCTAssertEqual(items.map(\.displayName), ["Inter Regular.ttf", "Serif.OTF"], "order kept, non-fonts skipped")
        for (item, source) in zip(items, [ttf, otf]) {
            XCTAssertEqual(item.origin, .files)
            XCTAssertTrue(item.isTemporaryCopy)
            XCTAssertNil(item.bookmark)
            let copy = try XCTUnwrap(URL(string: item.uri))
            XCTAssertTrue(copy.isFileURL)
            // <cache>/danaview/editor/work/picks/<uuid>/<name>
            XCTAssertEqual(copy.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path,
                           fixture.paths.workPicks.resolvingSymlinksInPath().path)
            XCTAssertNotNil(UUID(uuidString: copy.deletingLastPathComponent().lastPathComponent))
            XCTAssertEqual(copy.lastPathComponent, item.displayName)
            XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: source), "byte-identical copy")
            XCTAssertEqual(item.sizeBytes, Int64(try Data(contentsOf: source).count))
        }
        // The picked file stays where it is and the copy is independent of it.
        XCTAssertTrue(FileManager.default.fileExists(atPath: ttf.path))
        try FileManager.default.removeItem(at: ttf)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(URL(string: items[0].uri)).path))
        XCTAssertEqual(ScopedAccessRegistry.shared.count(otf), 0, "security scope released after the copy")
    }

    func testMixedPicksCopyFontsAndKeepOtherKindsByReference() throws {
        let font = fixture.roots.base.appendingPathComponent("Files/a.ttf")
        let cube = fixture.roots.base.appendingPathComponent("Files/look.cube")
        for url in [font, cube] { try writePatternFile(url, size: 64) }
        let items = MediaPicker.filesItems([cube, font], kinds: [.lut, .font], picksDirectory: fixture.paths.workPicks)
        XCTAssertEqual(items.map(\.displayName), ["look.cube", "a.ttf"])
        XCTAssertFalse(items[0].isTemporaryCopy)
        XCTAssertNotNil(items[0].bookmark)
        XCTAssertTrue(items[1].isTemporaryCopy)
        XCTAssertNil(items[1].bookmark)
    }

    func testAFontThatCannotBeCopiedFailsThePickWhenNothingElseWasPicked() throws {
        let gone = fixture.roots.base.appendingPathComponent("Files/missing.ttf")
        let result = MediaPicker.filesResult([gone], kinds: [.font], picksDirectory: fixture.paths.workPicks)
        XCTAssertThrowsError(try result.get())
        XCTAssertTrue(MediaPicker.filesItems([gone], kinds: [.font], picksDirectory: fixture.paths.workPicks).isEmpty)

        // With another item picked, the failed font is skipped.
        let ok = fixture.roots.base.appendingPathComponent("Files/ok.otf")
        try writePatternFile(ok, size: 32)
        let items = try MediaPicker.filesResult([gone, ok], kinds: [.font], picksDirectory: fixture.paths.workPicks).get()
        XCTAssertEqual(items.map(\.displayName), ["ok.otf"])

        // Without a picks directory a font cannot be copied.
        XCTAssertThrowsError(try MediaPicker.filesResult([ok], kinds: [.font], picksDirectory: nil).get())
    }

    func testFontCopyNamesAreSanitized() throws {
        let source = fixture.roots.base.appendingPathComponent("Files/.hidden.ttf")
        try writePatternFile(source, size: 16)
        let item = try MediaPicker.copyFont(source, into: fixture.paths.workPicks)
        XCTAssertEqual(item.displayName, "hidden.ttf")
    }
}

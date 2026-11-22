// OWNER: IOS-15 (font kind: AIS-24)
//
// Pickers (ARCH §9.1, §15), on main:
// - Photos: PHPickerViewController without a photo library (no NSPhotoLibraryUsageDescription),
//   `preferredAssetRepresentationMode = .current` (HEVC and other originals are never
//   transcoded), multi-select when requested, video/image filters. Inside
//   `NSItemProvider.loadFileRepresentation`'s completion handler — before it returns, because the
//   system deletes its temp file then and Dart only runs after the channel hop — the file is
//   cloned with APFS `clonefile` (copy fallback) into `<cache>/danaview/editor/work/picks/<uuid>/<name>`
//   and that path is returned with `isTemporaryCopy = true`. Dart hashes it and moves it into
//   `media/` (ARCH §9.1); `work/picks/` older than 24 h is wiped by DiskCache.
// - Files: UIDocumentPickerViewController with `asCopy: false` (the user's file stays where it
//   is): video, audio, image, `.cube` (public.data + extension check) and srt/vtt. Each URL comes
//   back with a bookmark made inside its security scope (`origin = files`, not a temp copy).
// - Fonts (AIS-24, AI_STUDIO_PLAN D-61): Files only (a Photos request without video or image is an
//   invalid argument). The document picker offers `public.truetype-ttf-font` and
//   `public.opentype-font` (the `.ttf` / `.otf` system types, verified on iOS by
//   FontPickTests); a picked `.ttf` / `.otf` is copied, coordinated and inside its security scope,
//   into `<cache>/danaview/editor/work/picks/<uuid>/<name>` and returned with
//   `isTemporaryCopy = true` and no bookmark (the font library reads the copy once; `work/picks/`
//   is wiped after 24 h). A font that fails to copy is skipped; when every picked item failed the
//   pick fails with the first error. Nothing is logged but error codes (rule 30).
// - An empty list means cancelled. One picker at a time (`busy` otherwise).
//
// `ItemProviderImport` is shared with the drop target (IOS-16): it classifies providers by kind,
// and loads/clones them into a work directory.

import Flutter
import Foundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Item provider import (picks and drops)

enum ItemProviderImport {
    /// Extensions accepted for the kinds that have no system UTType.
    static let lutExtensions: Set<String> = ["cube"]
    static let subtitleExtensions: Set<String> = ["srt", "vtt"]
    /// Font extensions the font library imports (D-61); collections (`.ttc`) and others are not fonts here.
    static let fontExtensions: Set<String> = ["ttf", "otf"]

    /// The type identifier to load from [provider] and the kind it matched, or nil when no
    /// registered representation is one of [kinds].
    static func classify(_ provider: NSItemProvider, kinds: Set<MediaPickKindMsg>) -> (typeIdentifier: String, kind: MediaPickKindMsg)? {
        let suggestedExtension = provider.suggestedName.map { ($0 as NSString).pathExtension.lowercased() } ?? ""
        for identifier in provider.registeredTypeIdentifiers {
            guard let type = UTType(identifier) else { continue }
            if let kind = kind(of: type, extension: suggestedExtension, kinds: kinds) {
                return (identifier, kind)
            }
        }
        return nil
    }

    /// The kind of a file of [type] / [ext] among [kinds].
    static func kind(of type: UTType?, extension ext: String, kinds: Set<MediaPickKindMsg>) -> MediaPickKindMsg? {
        let typeExtension = type?.preferredFilenameExtension?.lowercased() ?? ""
        let extensions: Set<String> = [ext.lowercased(), typeExtension]
        if kinds.contains(.lut), !extensions.isDisjoint(with: lutExtensions) { return .lut }
        if kinds.contains(.subtitle), !extensions.isDisjoint(with: subtitleExtensions) { return .subtitle }
        if kinds.contains(.font), fontExtensions.contains(ext.lowercased()) { return .font }
        guard let type = type else { return nil }
        if kinds.contains(.video), type.conforms(to: .movie) { return .video }
        if kinds.contains(.audio), type.conforms(to: .audio) { return .audio }
        if kinds.contains(.image), type.conforms(to: .image) { return .image }
        return nil
    }

    /// Loads every supported provider into `<directory>/<uuid>/<name>` (in order; unsupported or
    /// failed items are skipped). [completion] runs once on an arbitrary queue with the items, or
    /// with the first error when every supported item failed.
    static func load(
        _ providers: [NSItemProvider], kinds: Set<MediaPickKindMsg>, into directory: URL, origin: PickOriginMsg,
        completion: @escaping (Result<[PickedMediaMsg], Error>) -> Void
    ) {
        let group = DispatchGroup()
        let lock = NSLock()
        var results = [PickedMediaMsg?](repeating: nil, count: providers.count)
        var firstError: Error?
        var attempted = 0
        for (index, provider) in providers.enumerated() {
            guard let (typeIdentifier, _) = classify(provider, kinds: kinds) else { continue }
            attempted += 1
            group.enter()
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                // Runs before the provider deletes its temp file: clone it now.
                defer { group.leave() }
                do {
                    guard let url = url else { throw error.map(EngineError.from) ?? EngineError(.io, "item has no file") }
                    let name = displayName(suggested: provider.suggestedName, file: url)
                    let copy = try cloneIntoWork(url, directory: directory, name: name)
                    let size = (try? FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? NSNumber)?.int64Value
                    let item = PickedMediaMsg(
                        uri: copy.absoluteString, displayName: name, origin: origin, isTemporaryCopy: true, bookmark: nil,
                        sizeBytes: size)
                    lock.lock()
                    results[index] = item
                    lock.unlock()
                } catch {
                    Log.error(.platform, "item load failed: \(EngineError.from(error).code.rawValue)")
                    lock.lock()
                    if firstError == nil { firstError = error }
                    lock.unlock()
                }
            }
        }
        group.notify(queue: .global(qos: .userInitiated)) {
            let items = results.compactMap { $0 }
            if items.isEmpty, attempted > 0, let error = firstError {
                completion(.failure(EngineError.from(error)))
            } else {
                completion(.success(items))
            }
        }
    }

    /// The user-facing name of an item: the suggested name with the file's extension.
    static func displayName(suggested: String?, file: URL) -> String {
        let ext = file.pathExtension
        guard var name = suggested?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return sanitize(file.lastPathComponent)
        }
        if !ext.isEmpty && !sameFileType((name as NSString).pathExtension, ext) {
            name += "." + ext
        }
        return sanitize(name)
    }

    /// Whether two extensions name the same file type (`jpg`/`jpeg`, `MOV`/`mov`, `tif`/`tiff`).
    static func sameFileType(_ a: String, _ b: String) -> Bool {
        let a = a.lowercased(), b = b.lowercased()
        if a == b { return true }
        guard !a.isEmpty, !b.isEmpty, let typeA = UTType(filenameExtension: a), let typeB = UTType(filenameExtension: b),
            !typeA.isDynamic, !typeB.isDynamic
        else { return false }
        return typeA == typeB
    }

    /// A single safe path component (no separators, NUL or leading dots; at most 200 UTF-8 bytes).
    static func sanitize(_ name: String) -> String {
        var cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\u{0}", with: "")
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty { cleaned = "media" }
        while cleaned.utf8.count > 200 {
            let ext = (cleaned as NSString).pathExtension
            let stem = (cleaned as NSString).deletingPathExtension
            guard stem.count > 1 else { break }
            cleaned = String(stem.dropLast(max(1, stem.count / 4))) + (ext.isEmpty ? "" : "." + ext)
        }
        return cleaned
    }

    /// Clones [source] into a new `<directory>/<uuid>/<name>` (APFS clonefile, copy fallback).
    static func cloneIntoWork(_ source: URL, directory: URL, name: String) throws -> URL {
        let folder = directory.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw EngineError.from(error)
        }
        let destination = folder.appendingPathComponent(sanitize(name), isDirectory: false)
        if clonefile(source.path, destination.path, 0) == 0 { return destination }
        let cloneErrno = errno
        Log.debug(.platform, "clonefile failed (errno \(cloneErrno)); copying")
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw EngineError.from(error)
        }
    }
}

// MARK: - Picker

final class MediaPicker: NSObject, MediaPicking {
    private let context: EngineContext
    /// The running picker session (main thread); retained until it replies.
    private var active: AnyObject?

    init(context: EngineContext) {
        self.context = context
    }

    func pick(_ request: MediaPickRequestMsg, reply: @escaping EngineReply<[PickedMediaMsg]>) {
        guard active == nil else {
            reply(.failure(EngineError(.busy, "a picker is already open", retryable: true)))
            return
        }
        do {
            let paths = try context.requirePaths()
            guard let presenter = context.presentingViewController() else {
                throw EngineError(.internal, "no view controller to present the picker")
            }
            let finish: EngineReply<[PickedMediaMsg]> = { [weak self] result in
                DispatchQueue.main.async {
                    self?.active = nil
                    reply(result)
                }
            }
            let kinds = Set(request.kinds)
            switch request.source {
            case .photos:
                let configuration = try MediaPicker.photosConfiguration(request)
                let session = PhotosPickSession(kinds: kinds, directory: paths.workPicks, reply: finish)
                let controller = PHPickerViewController(configuration: configuration)
                controller.delegate = session
                controller.presentationController?.delegate = session
                active = session
                presenter.present(controller, animated: true)
            case .files:
                let controller = UIDocumentPickerViewController(
                    forOpeningContentTypes: MediaPicker.documentTypes(kinds), asCopy: false)
                controller.allowsMultipleSelection = request.multiple
                let session = FilesPickSession(kinds: kinds, picksDirectory: paths.workPicks, reply: finish)
                controller.delegate = session
                controller.presentationController?.delegate = session
                active = session
                presenter.present(controller, animated: true)
            }
        } catch {
            reply(.failure(error))
        }
    }

    /// The PHPicker configuration of [request] (no library: no permission prompt).
    static func photosConfiguration(_ request: MediaPickRequestMsg) throws -> PHPickerConfiguration {
        var configuration = PHPickerConfiguration()
        configuration.preferredAssetRepresentationMode = .current
        configuration.selectionLimit = request.multiple ? 0 : 1
        let kinds = Set(request.kinds)
        switch (kinds.contains(.video), kinds.contains(.image)) {
        case (true, true): configuration.filter = .any(of: [.videos, .images])
        case (true, false): configuration.filter = .videos
        case (false, true): configuration.filter = .images
        case (false, false):
            throw EngineError.invalidArgument("request.kinds", "Photos offers only video and image")
        }
        return configuration
    }

    /// Content types the document picker offers for [kinds].
    static func documentTypes(_ kinds: Set<MediaPickKindMsg>) -> [UTType] {
        var types: [UTType] = []
        if kinds.contains(.video) { types.append(.movie) }
        if kinds.contains(.audio) { types.append(.audio) }
        if kinds.contains(.image) { types.append(.image) }
        if kinds.contains(.subtitle) {
            types += ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        }
        // `.cube` has no system type: offer public.data and check the extension after the pick.
        if kinds.contains(.lut) || kinds.contains(.subtitle) { types.append(.data) }
        if kinds.contains(.font) { types += fontTypes }
        return types
    }

    /// The system types of `.ttf` and `.otf` files (the fonts the library imports).
    static let fontTypeIdentifiers = ["public.truetype-ttf-font", "public.opentype-font"]

    /// [fontTypeIdentifiers] as types, or `public.font` when the system declares neither.
    static var fontTypes: [UTType] {
        let types = fontTypeIdentifiers.compactMap { UTType($0) }
        return types.isEmpty ? [.font] : types
    }

    /// The picked Files URLs of [kinds] as messages with bookmarks (security scope held while
    /// the bookmark and size are read). Fonts are copied into [picksDirectory] (skipped without
    /// one, or when the copy fails); see [filesResult].
    static func filesItems(
        _ urls: [URL], kinds: Set<MediaPickKindMsg>, picksDirectory: URL? = nil, scopes: ScopedAccessRegistry = .shared
    ) -> [PickedMediaMsg] {
        (try? filesResult(urls, kinds: kinds, picksDirectory: picksDirectory, scopes: scopes).get()) ?? []
    }

    /// [filesItems] with failures: the items in order, or the first error when every supported
    /// item failed (a font copy; the other kinds are kept by reference and cannot fail).
    static func filesResult(
        _ urls: [URL], kinds: Set<MediaPickKindMsg>, picksDirectory: URL?, scopes: ScopedAccessRegistry = .shared
    ) -> Result<[PickedMediaMsg], Error> {
        var items: [PickedMediaMsg] = []
        var firstError: Error?
        for url in urls {
            let ext = url.pathExtension
            guard let kind = ItemProviderImport.kind(of: UTType(filenameExtension: ext), extension: ext, kinds: kinds) else {
                Log.info(.platform, "picked file of an unsupported kind skipped")
                continue
            }
            if kind == .font {
                do {
                    guard let directory = picksDirectory else { throw EngineError(.internal, "no picks directory for a font pick") }
                    items.append(try scopes.with(url) { try copyFont(url, into: directory) })
                } catch {
                    Log.error(.platform, "font pick copy failed: \(EngineError.from(error).code.rawValue)")
                    if firstError == nil { firstError = error }
                }
                continue
            }
            items.append(
                scopes.with(url) {
                    let bookmark = try? MediaAccess.bookmarkData(url)
                    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
                    return PickedMediaMsg(
                        uri: url.standardizedFileURL.absoluteString, displayName: url.lastPathComponent, origin: .files,
                        isTemporaryCopy: false, bookmark: bookmark.map { FlutterStandardTypedData(bytes: $0) }, sizeBytes: size)
                })
        }
        if items.isEmpty, let error = firstError { return .failure(EngineError.from(error)) }
        return .success(items)
    }

    /// Copies the picked font [url] (security scope held by the caller) into a new
    /// `<directory>/<uuid>/<name>`, reading through a file coordinator so a file provider can
    /// materialize it first, and returns the temporary-copy message.
    static func copyFont(_ url: URL, into directory: URL) throws -> PickedMediaMsg {
        let name = ItemProviderImport.sanitize(url.lastPathComponent)
        var coordinationError: NSError?
        var result: Result<URL, Error> = .failure(EngineError(.io, "font was not read"))
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
            result = Result { try ItemProviderImport.cloneIntoWork(readable, directory: directory, name: name) }
        }
        if let error = coordinationError { throw EngineError.from(error) }
        let copy = try result.get()
        let size = (try? FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? NSNumber)?.int64Value
        return PickedMediaMsg(
            uri: copy.absoluteString, displayName: name, origin: .files, isTemporaryCopy: true, bookmark: nil, sizeBytes: size)
    }
}

/// One PHPicker presentation.
private final class PhotosPickSession: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private let kinds: Set<MediaPickKindMsg>
    private let directory: URL
    private var reply: EngineReply<[PickedMediaMsg]>?

    init(kinds: Set<MediaPickKindMsg>, directory: URL, reply: @escaping EngineReply<[PickedMediaMsg]>) {
        self.kinds = kinds
        self.directory = directory
        self.reply = reply
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let reply = reply else { return }
        self.reply = nil
        if results.isEmpty {
            reply(.success([]))
            return
        }
        ItemProviderImport.load(results.map(\.itemProvider), kinds: kinds, into: directory, origin: .photos, completion: reply)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard let reply = reply else { return }
        self.reply = nil
        reply(.success([]))
    }
}

/// One document picker presentation.
private final class FilesPickSession: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private let kinds: Set<MediaPickKindMsg>
    private let picksDirectory: URL
    private var reply: EngineReply<[PickedMediaMsg]>?

    init(kinds: Set<MediaPickKindMsg>, picksDirectory: URL, reply: @escaping EngineReply<[PickedMediaMsg]>) {
        self.kinds = kinds
        self.picksDirectory = picksDirectory
        self.reply = reply
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let reply = reply else { return }
        self.reply = nil
        let (kinds, directory) = (self.kinds, picksDirectory)
        guard kinds.contains(.font) else {
            reply(MediaPicker.filesResult(urls, kinds: kinds, picksDirectory: directory))
            return
        }
        // Font copies read files (possibly through a file provider): off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            reply(MediaPicker.filesResult(urls, kinds: kinds, picksDirectory: directory))
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishCancelled()
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishCancelled()
    }

    private func finishCancelled() {
        guard let reply = reply else { return }
        self.reply = nil
        reply(.success([]))
    }
}

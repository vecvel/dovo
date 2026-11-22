// OWNER: MI-01
//
// Media info's native readers (More › Tools › Media info), on a plain method channel beside the
// frozen Pigeon surface (lib/src/native_media_info.dart):
//
// * readImage: ImageIO's properties of the first image (`CGImageSourceCopyPropertiesAtIndex`):
//   type, pixel size, frame count, colour model, profile, bit depth, alpha, orientation, the HDR
//   transfer of the profile (PQ, HLG), an embedded HDR gain map (Apple or ISO 21496-1), a depth or
//   portrait-matte map, the Live Photo content identifier of Apple's maker note, the camera EXIF
//   (make, model, lens, focal length and its 35 mm equivalent, f-number, exposure time, ISO, flash,
//   exposure bias, white balance), the capture date with its offset, and the GPS position.
// * readPdf: PDFKit's version, encryption and permissions, then (when it opens without a password)
//   the page count, the first page's crop box and rotation, the document attributes (title, author,
//   subject, keywords, creator, producer, dates), whether it has an outline, a sampled text layer
//   (the first few pages), form fields and an annotation count over the first pages.
//
// Values are plain strings, numbers and booleans (dates as milliseconds since 1970). Work runs off
// the main thread. Files are opened read-only (rule 27); nothing is logged (rule 30) or sent over
// a network (rule 21): the location goes back to the app only.

import Foundation
import ImageIO

#if canImport(PDFKit)
import PDFKit
#endif

#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

/// The method channel of Media info's readers.
final class MediaInfoChannel {
  static let name = "danaview_library_native/media_info"

  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "danaview.library.mediainfo", qos: .userInitiated)

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: Self.name, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result: result) }
  }

  func detach() {
    channel.setMethodCallHandler(nil)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any], let path = args["path"] as? String, !path.isEmpty else {
      return result(FlutterError(code: "invalidArgument", message: "path missing", details: nil))
    }
    let url = URL(fileURLWithPath: path)
    let read: (URL) -> [String: Any]?
    switch call.method {
    case "readImage": read = MediaInfoReader.image
    case "readPdf": read = MediaInfoReader.pdf
    default: return result(FlutterMethodNotImplemented)
    }
    queue.async {
      let value = read(url)
      DispatchQueue.main.async {
        if let value = value {
          result(value)
        } else {
          result(FlutterError(code: "unreadable", message: "the file could not be read", details: nil))
        }
      }
    }
  }
}

/// The Flutter-free readers (testable without an engine).
enum MediaInfoReader {
  /// Pages whose annotations and form fields are counted; larger documents report how many were.
  static let annotationPageLimit = 200

  /// Pages checked for a text layer.
  static let textSamplePages = 5

  // MARK: Images

  static func image(at url: URL) -> [String: Any]? {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
    let count = CGImageSourceGetCount(source)
    guard count > 0 else { return nil }
    var out: [String: Any] = ["frameCount": count]
    if let type = CGImageSourceGetType(source) { out["uti"] = type as String }
    guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else { return out }

    out["width"] = int(props[kCGImagePropertyPixelWidth])
    out["height"] = int(props[kCGImagePropertyPixelHeight])
    out["depth"] = int(props[kCGImagePropertyDepth])
    out["orientation"] = int(props[kCGImagePropertyOrientation])
    out["colorModel"] = string(props[kCGImagePropertyColorModel])
    out["hasAlpha"] = props[kCGImagePropertyHasAlpha] as? Bool
    let profile = string(props[kCGImagePropertyProfileName])
    out["profileName"] = profile
    if let profile = profile?.uppercased() {
      if profile.contains("PQ") || (profile.contains("2100") && !profile.contains("HLG")) {
        out["hdrTransfer"] = "PQ"
      } else if profile.contains("HLG") {
        out["hdrTransfer"] = "HLG"
      }
    }

    let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
    out["make"] = string(tiff[kCGImagePropertyTIFFMake])
    out["model"] = string(tiff[kCGImagePropertyTIFFModel])
    out["software"] = string(tiff[kCGImagePropertyTIFFSoftware])

    let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
    out["lensModel"] = string(exif[kCGImagePropertyExifLensModel])
    out["lensMake"] = string(exif[kCGImagePropertyExifLensMake])
    out["focalLength"] = double(exif[kCGImagePropertyExifFocalLength])
    out["focalLength35"] = int(exif[kCGImagePropertyExifFocalLenIn35mmFilm])
    out["fNumber"] = double(exif[kCGImagePropertyExifFNumber])
    out["exposureTime"] = double(exif[kCGImagePropertyExifExposureTime])
    out["exposureBias"] = double(exif[kCGImagePropertyExifExposureBiasValue])
    out["flash"] = int(exif[kCGImagePropertyExifFlash])
    out["whiteBalance"] = int(exif[kCGImagePropertyExifWhiteBalance])
    if let speeds = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = speeds.first {
      out["iso"] = first.intValue
    }
    out["dateTimeOriginal"] = string(exif[kCGImagePropertyExifDateTimeOriginal]) ?? string(tiff[kCGImagePropertyTIFFDateTime])
    out["offsetTimeOriginal"] = string(exif[kCGImagePropertyExifOffsetTimeOriginal])

    if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
       var latitude = double(gps[kCGImagePropertyGPSLatitude]),
       var longitude = double(gps[kCGImagePropertyGPSLongitude]) {
      if string(gps[kCGImagePropertyGPSLatitudeRef])?.uppercased() == "S" { latitude = -latitude }
      if string(gps[kCGImagePropertyGPSLongitudeRef])?.uppercased() == "W" { longitude = -longitude }
      out["latitude"] = latitude
      out["longitude"] = longitude
      if var altitude = double(gps[kCGImagePropertyGPSAltitude]) {
        if int(gps[kCGImagePropertyGPSAltitudeRef]) == 1 { altitude = -altitude }
        out["altitude"] = altitude
      }
    }

    // Apple's maker note: key 17 is the content identifier that pairs a Live Photo's still with its
    // video. Only iPhone photos can say "no".
    let isApple = (out["make"] as? String)?.lowercased() == "apple"
    if let maker = props[kCGImagePropertyMakerAppleDictionary] as? [String: Any] {
      out["livePhoto"] = maker["17"] != nil
    } else if isApple {
      out["livePhoto"] = false
    }

    if #available(iOS 18.0, macOS 15.0, *),
       CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil {
      out["gainMap"] = "ISO 21496-1"
    } else if #available(iOS 14.1, macOS 11.0, *),
              CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
      out["gainMap"] = "Apple"
    }
    let depthTypes = [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypePortraitEffectsMatte]
    out["depthMap"] = depthTypes.contains { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil }
    return out
  }

  // MARK: PDFs

  static func pdf(at url: URL) -> [String: Any]? {
    #if canImport(PDFKit)
    guard let doc = PDFDocument(url: url) else { return nil }
    var out: [String: Any] = [
      "majorVersion": doc.majorVersion,
      "minorVersion": doc.minorVersion,
      "encrypted": doc.isEncrypted,
      "locked": doc.isLocked,
      "allowsCopying": doc.allowsCopying,
      "allowsPrinting": doc.allowsPrinting,
    ]
    // A locked document hides its pages and metadata until it is unlocked with a password.
    guard !doc.isLocked else { return out }

    out["pageCount"] = doc.pageCount
    if let first = doc.page(at: 0) {
      let box = first.bounds(for: .cropBox)
      out["pageWidth"] = Double(box.width)
      out["pageHeight"] = Double(box.height)
      out["pageRotation"] = first.rotation
    }
    let attributes = doc.documentAttributes ?? [:]
    func attribute(_ key: PDFDocumentAttribute) -> Any? { attributes[key] ?? attributes[key.rawValue] }
    out["title"] = string(attribute(.titleAttribute))
    out["author"] = string(attribute(.authorAttribute))
    out["subject"] = string(attribute(.subjectAttribute))
    out["creator"] = string(attribute(.creatorAttribute))
    out["producer"] = string(attribute(.producerAttribute))
    if let words = attribute(.keywordsAttribute) as? [Any] {
      let joined = words.compactMap { string($0) }.joined(separator: ", ")
      if !joined.isEmpty { out["keywords"] = joined }
    } else {
      out["keywords"] = string(attribute(.keywordsAttribute))
    }
    if let created = attribute(.creationDateAttribute) as? Date { out["creationDate"] = created.timeIntervalSince1970 * 1000 }
    if let modified = attribute(.modificationDateAttribute) as? Date { out["modificationDate"] = modified.timeIntervalSince1970 * 1000 }
    out["hasOutline"] = (doc.outlineRoot?.numberOfChildren ?? 0) > 0

    var hasText = false
    for index in 0..<min(doc.pageCount, textSamplePages) {
      if let text = doc.page(at: index)?.string, text.contains(where: { !$0.isWhitespace }) {
        hasText = true
        break
      }
    }
    out["hasText"] = hasText

    var annotations = 0
    var forms = false
    let checked = min(doc.pageCount, annotationPageLimit)
    for index in 0..<checked {
      autoreleasepool {
        guard let page = doc.page(at: index) else { return }
        for annotation in page.annotations {
          switch annotation.type ?? "" {
          case "Widget": forms = true
          case "Link", "Popup": break
          default: annotations += 1
          }
        }
      }
    }
    out["annotationCount"] = annotations
    out["hasForms"] = forms
    if checked < doc.pageCount { out["pagesChecked"] = checked }
    return out
    #else
    return nil
    #endif
  }

  // MARK: Values

  private static func string(_ value: Any?) -> String? {
    guard let text = value as? String else { return nil }
    let trimmed = text.replacingOccurrences(of: "\u{0}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func double(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber else { return nil }
    let d = number.doubleValue
    return d.isFinite ? d : nil
  }

  private static func int(_ value: Any?) -> Int? {
    (value as? NSNumber)?.intValue
  }
}

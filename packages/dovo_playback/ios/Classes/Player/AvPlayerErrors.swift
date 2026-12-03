// OWNER: HYB-01
//
// AVFoundation errors as the contract's `errorCode`: `unsupported` (the hybrid hands over to
// libmpv), `network`, `decode` or `other`, with debug text made of error domains and codes only,
// never a URL, a path or a title (rule 30).

import AVFoundation
import Foundation
import DovoMediaEngine

enum AvErrorCode: String {
  case unsupported
  case network
  case decode
  /// A disc whose streams are still encrypted (AACS, BD+, CSS): never played, never handed over.
  case encrypted
  case other
}

/// One mapped error.
struct AvMappedError {
  let code: AvErrorCode
  let message: String

  static func unsupported(_ message: String) -> AvMappedError {
    AvMappedError(code: .unsupported, message: message)
  }
}

enum AvErrorMapper {
  /// The AVFoundation codes meaning "AVFoundation can't play this", which libmpv may.
  private static let unsupportedCodes: Set<AVError.Code> = [
    .fileFormatNotRecognized,
    .fileFailedToParse,
    .failedToParse,
    .decoderNotFound,
    .contentIsProtected,
    .contentIsNotAuthorized,
    .operationNotSupportedForAsset,
    .incompatibleAsset,
    .formatUnsupported,
    .undecodableMediaData,
  ]

  private static let decodeCodes: Set<AVError.Code> = [
    .decodeFailed,
    .decoderTemporarilyUnavailable,
  ]

  private static let networkCodes: Set<AVError.Code> = [
    .serverIncorrectlyConfigured,
    .contentIsUnavailable,
    .failedToLoadMediaData,
    .noLongerPlayable,
  ]

  /// Domains and codes of [error] and its underlying errors, outermost first.
  static func chain(_ error: Error) -> [NSError] {
    var out: [NSError] = []
    var current: NSError? = error as NSError
    while let e = current, out.count < 4 {
      out.append(e)
      current = e.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return out
  }

  /// Debug text of [error]: `domain code` pairs only.
  static func describe(_ error: Error) -> String {
    chain(error).map { "\($0.domain) \($0.code)" }.joined(separator: " < ")
  }

  /// [error] as a contract error; [isLocal] makes URL-layer errors `other` (a missing file is not a
  /// network problem).
  static func map(_ error: Error, isLocal: Bool) -> AvMappedError {
    let message = describe(error)
    for e in chain(error) {
      if e.domain == AVFoundationErrorDomain, let code = AVError.Code(rawValue: e.code) {
        if unsupportedCodes.contains(code) { return AvMappedError(code: .unsupported, message: message) }
        if decodeCodes.contains(code) { return AvMappedError(code: .decode, message: message) }
        if networkCodes.contains(code) {
          return AvMappedError(code: isLocal ? .other : .network, message: message)
        }
      }
      if e.domain == NSURLErrorDomain {
        return AvMappedError(code: isLocal ? .other : .network, message: message)
      }
    }
    return AvMappedError(code: .other, message: message)
  }
}

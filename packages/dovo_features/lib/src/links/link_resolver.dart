// OWNER: §3B Open any link (docs/v1.2/player/ENGINE_TODO.md)
//
// What a link is, told from its content: one resolver for Open link, the share sheet, the
// clipboard and `dovo://` links. Stream schemes (RTSP, RTMP, SRT, UDP, …) and HLS/DASH manifests
// are always video and never probed. An http(s) link is asked for its first bytes (one GET with a
// small Range, redirects followed): the Content-Type decides when it names a type Dovo knows, then
// the bytes themselves (magic numbers), then the extension of the served name (Content-Disposition,
// the URL after redirects, the URL as given). The answer is a [LinkKind]: the player, the photo
// viewer, the document viewer, or nothing (with the reason).
//
// Nothing here logs a link, a name or a path (rule 30).

import 'dart:async';
import 'dart:convert' show latin1, utf8;
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_library/dovo_library.dart'
    show ClassifiedBy, DocumentKind, FileKind, classify, extensionOf, isGenericMime, normalizeMime;
import 'package:flutter/foundation.dart';

/// Where a link opens.
enum LinkKind {
  /// The player: video files and every stream (HLS, DASH, RTSP, RTMP, SRT, UDP, …).
  video,

  /// The player too, until the audio player (S10) takes audio links.
  audio,

  /// The photo viewer.
  image,

  /// The document viewer (PDF, Office, text, e-books, archives).
  document,

  /// Nothing in Dovo opens it; [LinkResolution.problem] says why.
  unknown,
}

/// Why a link opens nowhere.
enum LinkProblem {
  /// No answer: no connection, a timeout, a refused or malformed response.
  unreachable,

  /// 404 or 410.
  notFound,

  /// 401, 403 or 407.
  denied,

  /// Any other 4xx or 5xx answer.
  serverError,

  /// A web page (HTML), not a file.
  webPage,

  /// A file of a kind Dovo has no viewer for.
  unsupported,
}

/// What decided a [LinkResolution].
enum LinkDecidedBy {
  /// The scheme or a stream manifest's extension (never probed).
  stream,

  /// The server's Content-Type.
  contentType,

  /// The file's first bytes.
  content,

  /// The extension of the served or given name.
  extension,

  /// Nothing did ([LinkKind.unknown]).
  none,
}

/// The kind of a link and what is known about its file.
@immutable
final class LinkResolution {
  /// A resolution of [uri].
  const LinkResolution({
    required this.kind,
    required this.uri,
    required this.decidedBy,
    this.finalUri,
    this.fileName,
    this.mimeType,
    this.docKind,
    this.sizeBytes,
    this.problem,
    this.statusCode,
  });

  /// Where it opens.
  final LinkKind kind;

  /// The link as given.
  final Uri uri;

  /// What decided [kind].
  final LinkDecidedBy decidedBy;

  /// The link after redirects (null when not probed).
  final Uri? finalUri;

  /// The name the file is shown and saved as, with an extension that matches its type (null for
  /// streams).
  final String? fileName;

  /// The file's MIME type, when known (the server's, or the one its bytes show).
  final String? mimeType;

  /// The Documents sub-filter of a document.
  final DocumentKind? docKind;

  /// The file's size, when the server said.
  final int? sizeBytes;

  /// Why nothing opens it ([LinkKind.unknown] only).
  final LinkProblem? problem;

  /// The HTTP status of a [LinkProblem.notFound], [LinkProblem.denied] or
  /// [LinkProblem.serverError].
  final int? statusCode;

  /// The user-facing reason a link opens nowhere.
  String get message => switch (problem) {
        LinkProblem.unreachable => "Couldn't reach this link. Check the address and your connection.",
        LinkProblem.notFound => 'Nothing is at this link anymore.',
        LinkProblem.denied => 'This link needs a sign-in or a permission Dovo doesn’t have.',
        LinkProblem.serverError => 'The server couldn’t send this file (error ${statusCode ?? 0}).',
        LinkProblem.webPage =>
          'This link opens a web page, not a file. Use the link of the video, photo or document itself.',
        LinkProblem.unsupported || null => 'Dovo can’t open this kind of file.',
      };

  @override
  String toString() => 'LinkResolution(${kind.name} by ${decidedBy.name}${problem == null ? '' : ', ${problem!.name}'})';
}

// ---------------------------------------------------------------------------------------------
// The probe.
// ---------------------------------------------------------------------------------------------

/// What the first bytes of an http(s) link said.
@immutable
final class LinkProbeResult {
  /// A response.
  const LinkProbeResult({
    required this.statusCode,
    required this.finalUri,
    this.contentType,
    this.contentDisposition,
    this.totalBytes,
    this.head = const [],
  });

  /// The HTTP status (after redirects).
  final int statusCode;

  /// The link after redirects.
  final Uri finalUri;

  /// The `Content-Type` header.
  final String? contentType;

  /// The `Content-Disposition` header.
  final String? contentDisposition;

  /// The whole file's size (`Content-Range` total, or `Content-Length` of a full answer).
  final int? totalBytes;

  /// The first bytes of the body (up to [HttpLinkProbe.headBytes]).
  final List<int> head;
}

/// Asks an http(s) link for its first bytes.
abstract interface class LinkProbe {
  /// The answer for [uri]; throws when there is none (no connection, a timeout).
  Future<LinkProbeResult> probe(Uri uri);
}

/// The User-Agent of Dovo's own link requests.
const String linkUserAgent = 'Mozilla/5.0 (compatible; Dovo)';

/// [LinkProbe] over `dart:io`: one GET with `Range: bytes=0-<headBytes-1>`, up to eight redirects,
/// closed as soon as [headBytes] arrived.
final class HttpLinkProbe implements LinkProbe {
  /// A probe giving up after [timeout] at each step.
  const HttpLinkProbe({this.timeout = const Duration(seconds: 8), this.headBytes = 4096});

  /// The connect, answer and first-bytes timeout.
  final Duration timeout;

  /// How many bytes are read.
  final int headBytes;

  @override
  Future<LinkProbeResult> probe(Uri uri) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..userAgent = linkUserAgent;
    try {
      final request = await client.getUrl(uri).timeout(timeout);
      request
        ..followRedirects = true
        ..maxRedirects = 8;
      request.headers
        ..set(HttpHeaders.rangeHeader, 'bytes=0-${headBytes - 1}')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close().timeout(timeout);
      final head = await _readHead(response, headBytes).timeout(timeout);
      return LinkProbeResult(
        statusCode: response.statusCode,
        finalUri: _afterRedirects(uri, response.redirects),
        contentType: response.headers.value(HttpHeaders.contentTypeHeader),
        contentDisposition: response.headers.value('content-disposition'),
        totalBytes: _totalBytes(response.statusCode, response.headers.value(HttpHeaders.contentRangeHeader), response.contentLength),
        head: head,
      );
    } finally {
      client.close(force: true);
    }
  }
}

Future<Uint8List> _readHead(Stream<List<int>> body, int max) async {
  final out = BytesBuilder(copy: false);
  await for (final chunk in body) {
    final room = max - out.length;
    out.add(chunk.length > room ? chunk.sublist(0, room) : chunk);
    if (out.length >= max) break;
  }
  return out.takeBytes();
}

Uri _afterRedirects(Uri uri, List<RedirectInfo> redirects) {
  var at = uri;
  for (final r in redirects) {
    at = at.resolveUri(r.location);
  }
  return at;
}

/// The whole size: the total of a `Content-Range` (`bytes 0-4095/123456`), else the length of a
/// full (200) answer.
int? _totalBytes(int status, String? contentRange, int contentLength) {
  if (contentRange != null) {
    final slash = contentRange.lastIndexOf('/');
    final total = slash < 0 ? null : int.tryParse(contentRange.substring(slash + 1).trim());
    if (total != null && total >= 0) return total;
  }
  return status == 200 && contentLength >= 0 ? contentLength : null;
}

// ---------------------------------------------------------------------------------------------
// The decision.
// ---------------------------------------------------------------------------------------------

/// The schemes that are only ever streams.
const Set<String> _streamSchemes = {
  'rtsp', 'rtsps', 'rtmp', 'rtmps', 'mms', 'mmsh', 'mmst', 'srt', 'udp', 'rtp',
};

/// Manifest extensions: HLS and DASH play as video and are never probed.
const Set<String> _manifestExtensions = {'m3u8', 'm3u', 'mpd'};

const Set<String> _hlsMimes = {'application/vnd.apple.mpegurl', 'application/x-mpegurl', 'audio/mpegurl', 'audio/x-mpegurl'};
const Set<String> _dashMimes = {'application/dash+xml', 'video/vnd.mpeg.dash.mpd'};
const Set<String> _htmlMimes = {'text/html', 'application/xhtml+xml'};

/// MIME types servers send for anything: the bytes and the extension say more.
const Set<String> _weakMimes = {'text/plain'};

/// Script and page extensions a served name may carry: they say nothing about the file.
const Set<String> _webExtensions = {'php', 'asp', 'aspx', 'jsp', 'cgi', 'pl', 'do', 'action', 'html', 'htm'};

/// Resolves [uri]: stream schemes and manifests at once, http(s) through [probe].
Future<LinkResolution> resolveLink(Uri uri, {LinkProbe probe = const HttpLinkProbe()}) async {
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    final stream = _streamSchemes.contains(scheme);
    return LinkResolution(
      kind: stream ? LinkKind.video : LinkKind.unknown,
      uri: uri,
      decidedBy: stream ? LinkDecidedBy.stream : LinkDecidedBy.none,
      problem: stream ? null : LinkProblem.unsupported,
    );
  }
  if (isStreamManifestLink(uri)) return LinkResolution(kind: LinkKind.video, uri: uri, decidedBy: LinkDecidedBy.stream);
  LinkProbeResult? response;
  try {
    response = await probe.probe(uri);
  } on Object {
    response = null;
  }
  return decideLink(uri, response);
}

/// Whether [uri]'s path names an HLS or DASH manifest (or a Smooth Streaming one).
bool isStreamManifestLink(Uri uri) {
  final ext = extensionOf(_lastSegment(uri) ?? '');
  return _manifestExtensions.contains(ext) || uri.path.toLowerCase().contains('.ism/');
}

/// The kind of [uri] from its probe [response] (null: unreachable).
LinkResolution decideLink(Uri uri, LinkProbeResult? response) {
  if (response == null) return _byName(uri, null, _nameCandidates(uri, null), problem: LinkProblem.unreachable);
  final names = _nameCandidates(uri, response);
  final status = response.statusCode;
  if (status >= 400 && status != 416) {
    // The player has its own HTTP stack (headers, cookies, retries): a media link keeps going there.
    final media = _byName(uri, response, names, problem: LinkProblem.unsupported);
    if (media.kind == LinkKind.video || media.kind == LinkKind.audio) return media;
    final problem = switch (status) {
      404 || 410 => LinkProblem.notFound,
      401 || 403 || 407 => LinkProblem.denied,
      _ => LinkProblem.serverError,
    };
    return LinkResolution(
      kind: LinkKind.unknown,
      uri: uri,
      finalUri: response.finalUri,
      decidedBy: LinkDecidedBy.none,
      problem: problem,
      statusCode: status,
    );
  }

  final mime = normalizeMime(response.contentType);
  final sniffed = sniffLinkMime(response.head);
  if (_hlsMimes.contains(mime) || _dashMimes.contains(mime)) {
    return _resolved(uri, response, names, LinkKind.video, LinkDecidedBy.contentType, mime);
  }
  if (_hlsMimes.contains(sniffed) || _dashMimes.contains(sniffed)) {
    return _resolved(uri, response, names, LinkKind.video, LinkDecidedBy.content, sniffed);
  }

  // 1. A Content-Type Dovo knows.
  if (mime != null && !isGenericMime(mime) && !_weakMimes.contains(mime)) {
    if (_htmlMimes.contains(mime)) return _webPage(uri, response);
    final c = classify(mime: mime, fileName: '');
    if (c.decidedBy == ClassifiedBy.mime || c.decidedBy == ClassifiedBy.mimeFamily) {
      // A container type the bytes name more exactly (an Office file served as a ZIP).
      final exact = sniffed != null && sniffed != mime && _refines(mime, sniffed) ? sniffed : mime;
      return _resolved(uri, response, names, _kindOf(classify(mime: exact, fileName: '').kind), LinkDecidedBy.contentType, exact);
    }
  }

  // 2. The first bytes.
  if (sniffed != null) {
    if (_htmlMimes.contains(sniffed)) return _webPage(uri, response);
    final byName = _byName(uri, response, names, problem: LinkProblem.unsupported);
    // A bare ZIP or TIFF container: an Office, e-book or RAW extension says more.
    if ((sniffed == 'application/zip' && byName.kind == LinkKind.document) ||
        (sniffed == 'image/tiff' && byName.kind == LinkKind.image)) {
      return byName;
    }
    final c = classify(mime: sniffed, fileName: '');
    if (c.decidedBy != ClassifiedBy.fallback) {
      return _resolved(uri, response, names, _kindOf(c.kind), LinkDecidedBy.content, sniffed);
    }
  }

  // 3. The extension.
  final byName = _byName(uri, response, names, problem: LinkProblem.unsupported);
  if (byName.kind != LinkKind.unknown) return byName;
  // Text the server calls text and nothing contradicts.
  if (mime == 'text/plain') return _resolved(uri, response, names, LinkKind.document, LinkDecidedBy.contentType, mime);
  return byName;
}

LinkResolution _webPage(Uri uri, LinkProbeResult response) => LinkResolution(
      kind: LinkKind.unknown,
      uri: uri,
      finalUri: response.finalUri,
      decidedBy: LinkDecidedBy.contentType,
      mimeType: 'text/html',
      problem: LinkProblem.webPage,
    );

/// Whether [sniffed] names [declared]'s content more exactly (a ZIP that is an Office file or an
/// e-book; Ogg that is video).
bool _refines(String declared, String sniffed) =>
    (declared == 'application/zip' || declared == 'application/x-zip-compressed') && sniffed != 'application/zip' ||
    declared == 'application/ogg' && sniffed == 'video/ogg';

LinkKind _kindOf(FileKind kind) => switch (kind) {
      FileKind.video => LinkKind.video,
      FileKind.audio => LinkKind.audio,
      FileKind.photo => LinkKind.image,
      FileKind.document || FileKind.other => LinkKind.document,
    };

/// The kind the first name with a known extension gives, or [LinkKind.unknown] with [problem].
LinkResolution _byName(Uri uri, LinkProbeResult? response, List<String> names, {required LinkProblem problem}) {
  for (final name in names) {
    final ext = extensionOf(name);
    if (ext == null || _webExtensions.contains(ext)) continue;
    final c = classify(fileName: name);
    if (c.decidedBy != ClassifiedBy.extension) continue;
    return _resolved(uri, response, names, _kindOf(c.kind), LinkDecidedBy.extension, _mimeOfExtension[ext]);
  }
  return LinkResolution(
    kind: LinkKind.unknown,
    uri: uri,
    finalUri: response?.finalUri,
    decidedBy: LinkDecidedBy.none,
    problem: problem,
    statusCode: response?.statusCode,
  );
}

LinkResolution _resolved(Uri uri, LinkProbeResult? response, List<String> names, LinkKind kind, LinkDecidedBy by, String? mime) {
  final c = classify(mime: mime, fileName: names.isEmpty ? '' : names.first);
  return LinkResolution(
    kind: kind,
    uri: uri,
    finalUri: response?.finalUri,
    decidedBy: by,
    fileName: linkFileNameFor(names, mime),
    mimeType: mime,
    docKind: kind == LinkKind.document ? c.docKind ?? DocumentKind.other : null,
    sizeBytes: response?.totalBytes,
  );
}

// ---------------------------------------------------------------------------------------------
// Names.
// ---------------------------------------------------------------------------------------------

/// The names a link's file may have, best first: the Content-Disposition name, the last path
/// segment after redirects, the last path segment as given, the host.
List<String> _nameCandidates(Uri uri, LinkProbeResult? response) {
  final out = <String>[];
  void add(String? name) {
    final clean = name == null ? '' : _cleanName(name);
    if (clean.isNotEmpty && !out.contains(clean)) out.add(clean);
  }

  add(contentDispositionFileName(response?.contentDisposition));
  if (response != null) add(_lastSegment(response.finalUri));
  add(_lastSegment(uri));
  add(uri.host);
  return out;
}

String? _lastSegment(Uri uri) {
  try {
    return uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
  } on FormatException {
    return null;
  }
}

String _cleanName(String name) {
  var s = name.replaceAll(RegExp(r'[/\\:\x00-\x1f"*?<>|]'), '_').trim();
  while (s.startsWith('.')) {
    s = s.substring(1);
  }
  if (s.length > 120) {
    final ext = extensionOf(s);
    s = ext == null || ext.length > 10 ? s.substring(0, 120) : '${s.substring(0, 119 - ext.length)}.$ext';
  }
  return s;
}

/// The file name of a `Content-Disposition` header: `filename*` (RFC 5987) before `filename`.
String? contentDispositionFileName(String? header) {
  if (header == null) return null;
  String? plain;
  for (final part in header.split(';')) {
    final eq = part.indexOf('=');
    if (eq < 0) continue;
    final key = part.substring(0, eq).trim().toLowerCase();
    var value = part.substring(eq + 1).trim();
    if (key == 'filename*') {
      final quote = value.indexOf("''");
      final encoded = quote < 0 ? value : value.substring(quote + 2);
      try {
        final decoded = Uri.decodeComponent(encoded.replaceAll('"', ''));
        if (decoded.trim().isNotEmpty) return decoded.trim();
      } on Object {
        // A malformed escape: the plain name, if any.
      }
    } else if (key == 'filename') {
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) value = value.substring(1, value.length - 1);
      if (value.trim().isNotEmpty) plain = value.trim();
    }
  }
  return plain;
}

/// The best of [names] for a file of type [mime], with the extension that type takes when the
/// name has none or another type's (`download.php` served as a PDF is `download.pdf`).
String? linkFileNameFor(List<String> names, String? mime) {
  final want = _extensionOfMime[mime];
  if (names.isEmpty) return want == null ? null : 'Download.$want';
  if (want == null) return names.first;
  final wantRow = classify(fileName: 'x.$want').row.id;
  for (final name in names) {
    final c = classify(fileName: name);
    if (c.decidedBy == ClassifiedBy.extension && c.row.id == wantRow) return name;
  }
  final base = names.first;
  final ext = extensionOf(base);
  final stem = ext == null ? base : base.substring(0, base.length - ext.length - 1);
  return '${stem.isEmpty ? 'Download' : stem}.$want';
}

/// The extension a file of a MIME type is saved with.
const Map<String, String> _extensionOfMime = {
  'application/pdf': 'pdf',
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/gif': 'gif',
  'image/webp': 'webp',
  'image/heic': 'heic',
  'image/heif': 'heif',
  'image/avif': 'avif',
  'image/tiff': 'tiff',
  'image/bmp': 'bmp',
  'image/svg+xml': 'svg',
  'image/x-canon-cr3': 'cr3',
  'video/mp4': 'mp4',
  'video/quicktime': 'mov',
  'video/x-matroska': 'mkv',
  'video/webm': 'webm',
  'video/x-msvideo': 'avi',
  'video/mp2t': 'ts',
  'video/x-flv': 'flv',
  'video/mpeg': 'mpg',
  'video/x-ms-asf': 'asf',
  'video/ogg': 'ogv',
  'application/vnd.rn-realmedia': 'rm',
  'audio/mpeg': 'mp3',
  'audio/mp4': 'm4a',
  'audio/flac': 'flac',
  'audio/wav': 'wav',
  'audio/amr': 'amr',
  'application/ogg': 'ogg',
  'application/msword': 'doc',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document': 'docx',
  'application/vnd.ms-excel': 'xls',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet': 'xlsx',
  'application/vnd.ms-powerpoint': 'ppt',
  'application/vnd.openxmlformats-officedocument.presentationml.presentation': 'pptx',
  'application/vnd.oasis.opendocument.text': 'odt',
  'application/vnd.oasis.opendocument.spreadsheet': 'ods',
  'application/vnd.oasis.opendocument.presentation': 'odp',
  'application/rtf': 'rtf',
  'text/rtf': 'rtf',
  'text/plain': 'txt',
  'text/csv': 'csv',
  'text/markdown': 'md',
  'application/json': 'json',
  'application/zip': 'zip',
  'application/gzip': 'gz',
  'application/x-tar': 'tar',
  'application/x-7z-compressed': '7z',
  'application/vnd.rar': 'rar',
  'application/epub+zip': 'epub',
  'application/x-mobipocket-ebook': 'mobi',
};

/// The MIME type of a file saved with an extension (the reverse of [_extensionOfMime]).
final Map<String, String> _mimeOfExtension = {
  for (final e in _extensionOfMime.entries) e.value: e.key,
  'jpeg': 'image/jpeg',
  'tif': 'image/tiff',
  'm4v': 'video/mp4',
  'mpeg': 'video/mpeg',
  'rtf': 'application/rtf',
};

// ---------------------------------------------------------------------------------------------
// The first bytes.
// ---------------------------------------------------------------------------------------------

/// The MIME type [head] (a file's first bytes) shows, or null when it shows none Dovo knows.
/// HLS and DASH manifests and HTML pages are named too.
String? sniffLinkMime(List<int> head) {
  final b = head;
  bool at(int offset, List<int> magic) {
    if (b.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (b[offset + i] != magic[i]) return false;
    }
    return true;
  }

  bool ascii(int offset, String text) => at(offset, text.codeUnits);

  // Documents.
  if (_indexOf(b, '%PDF-'.codeUnits, limit: 1024) >= 0) return 'application/pdf';
  if (ascii(0, 'PK\x03\x04') || ascii(0, 'PK\x05\x06')) return _zipMime(b);
  if (at(0, const [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])) return _oleMime(b);
  if (ascii(0, r'{\rtf')) return 'application/rtf';
  if (ascii(0, 'Rar!\x1A\x07')) return 'application/vnd.rar';
  if (at(0, const [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) return 'application/x-7z-compressed';
  if (at(0, const [0x1F, 0x8B])) return 'application/gzip';
  if (ascii(257, 'ustar')) return 'application/x-tar';
  if (ascii(60, 'BOOKMOBI')) return 'application/x-mobipocket-ebook';

  // Images.
  if (at(0, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return 'image/png';
  if (at(0, const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (ascii(0, 'GIF87a') || ascii(0, 'GIF89a')) return 'image/gif';
  if (ascii(0, 'II*\x00') || ascii(0, 'MM\x00*')) return 'image/tiff';
  if (ascii(0, 'BM') && b.length > 18 && const {12, 40, 52, 56, 64, 108, 124}.contains(b[14]) && b[15] == 0 && b[16] == 0 && b[17] == 0) {
    return 'image/bmp';
  }

  // RIFF: WebP, AVI, WAVE.
  if (ascii(0, 'RIFF')) {
    if (ascii(8, 'WEBP')) return 'image/webp';
    if (ascii(8, 'AVI ')) return 'video/x-msvideo';
    if (ascii(8, 'WAVE')) return 'audio/wav';
  }

  // ISO base media (MP4, MOV, HEIF, AVIF, CR3, M4A).
  if (ascii(4, 'ftyp') && b.length >= 12) return _isoMime(b);

  // Other containers.
  if (at(0, const [0x1A, 0x45, 0xDF, 0xA3])) return _indexOf(b, 'webm'.codeUnits, limit: 64) >= 0 ? 'video/webm' : 'video/x-matroska';
  if (ascii(0, 'FLV\x01')) return 'video/x-flv';
  if (at(0, const [0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11])) return 'video/x-ms-asf';
  if (ascii(0, '.RMF')) return 'application/vnd.rn-realmedia';
  if (at(0, const [0x00, 0x00, 0x01, 0xBA]) || at(0, const [0x00, 0x00, 0x01, 0xB3])) return 'video/mpeg';
  if (b.length >= 377 && b[0] == 0x47 && b[188] == 0x47 && b[376] == 0x47) return 'video/mp2t';
  if (ascii(0, 'OggS')) return _indexOf(b, 'theora'.codeUnits) >= 0 ? 'video/ogg' : 'application/ogg';

  // Audio.
  if (ascii(0, 'ID3')) return 'audio/mpeg';
  if (ascii(0, 'fLaC')) return 'audio/flac';
  if (ascii(0, '#!AMR')) return 'audio/amr';

  // Text: playlists, manifests, SVG, HTML.
  final text = _leadingText(b);
  if (text.startsWith('#EXTM3U')) return 'application/vnd.apple.mpegurl';
  final lower = text.toLowerCase();
  if (lower.startsWith('<?xml') || lower.startsWith('<mpd') || lower.startsWith('<svg') || lower.startsWith('<!--')) {
    if (lower.contains('<mpd')) return 'application/dash+xml';
    if (lower.contains('<svg')) return 'image/svg+xml';
    if (lower.contains('<html')) return 'text/html';
    return null;
  }
  if (lower.startsWith('<!doctype html') || lower.startsWith('<html') || lower.startsWith('<head') || lower.startsWith('<body')) {
    return 'text/html';
  }
  return null;
}

/// The start of [b] as text without a byte-order mark and leading white space ('' for binary).
String _leadingText(List<int> b) {
  var start = 0;
  if (b.length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) start = 3;
  final end = b.length < start + 512 ? b.length : start + 512;
  final slice = b.sublist(start, end);
  if (slice.contains(0)) return '';
  return utf8.decode(slice, allowMalformed: true).trimLeft();
}

int _indexOf(List<int> b, List<int> needle, {int? limit}) {
  final end = (limit == null || limit > b.length ? b.length : limit) - needle.length;
  outer:
  for (var i = 0; i <= end; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (b[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}

/// A ZIP's real type: an EPUB or OpenDocument file names its type in the first entry
/// (`mimetype`), an Office Open XML file has `[Content_Types].xml` and its `word/`, `xl/` or
/// `ppt/` parts.
String _zipMime(List<int> b) {
  if (b.length >= 30) {
    final nameLength = b[26] | b[27] << 8;
    final extraLength = b[28] | b[29] << 8;
    if (b.length >= 30 + nameLength && latin1.decode(b.sublist(30, 30 + nameLength)) == 'mimetype') {
      final start = 30 + nameLength + extraLength;
      final size = b[18] | b[19] << 8 | b[20] << 16 | b[21] << 24;
      if (size > 0 && size < 100 && b.length >= start + size) {
        final type = latin1.decode(b.sublist(start, start + size)).trim();
        if (type == 'application/epub+zip' || type.startsWith('application/vnd.oasis.opendocument.')) return type;
      }
    }
  }
  final text = latin1.decode(b);
  if (text.contains('[Content_Types].xml') || text.contains('_rels/.rels')) {
    if (text.contains('word/')) return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    if (text.contains('xl/')) return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    if (text.contains('ppt/')) return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
  }
  return 'application/zip';
}

/// An OLE2 compound file's type from the stream names in its directory (UTF-16LE), when the
/// directory is among the first bytes; null otherwise (the extension decides).
String? _oleMime(List<int> b) {
  List<int> utf16(String s) => [for (final c in s.codeUnits) ...[c, 0]];
  if (_indexOf(b, utf16('WordDocument')) >= 0) return 'application/msword';
  if (_indexOf(b, utf16('Workbook')) >= 0 || _indexOf(b, utf16('Book')) >= 0) return 'application/vnd.ms-excel';
  if (_indexOf(b, utf16('PowerPoint Document')) >= 0) return 'application/vnd.ms-powerpoint';
  return null;
}

/// An ISO base media file's type from its `ftyp` brands.
String _isoMime(List<int> b) {
  final boxSize = b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3];
  final end = boxSize >= 16 && boxSize <= b.length ? boxSize : (b.length < 64 ? b.length : 64);
  final brands = <String>[latin1.decode(b.sublist(8, 12))];
  for (var i = 16; i + 4 <= end; i += 4) {
    brands.add(latin1.decode(b.sublist(i, i + 4)));
  }
  final major = brands.first;
  if (brands.contains('avif') || brands.contains('avis')) return 'image/avif';
  if (const {'heic', 'heix', 'heim', 'heis', 'hevc', 'hevx'}.contains(major)) return 'image/heic';
  if (major == 'mif1' || major == 'msf1') return 'image/heif';
  if (major == 'crx ') return 'image/x-canon-cr3';
  if (major == 'qt  ') return 'video/quicktime';
  if (const {'M4A ', 'M4B ', 'M4P ', 'F4A '}.contains(major)) return 'audio/mp4';
  return 'video/mp4';
}

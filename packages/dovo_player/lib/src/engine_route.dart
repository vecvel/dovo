import 'package:dovo_domain/dovo_domain.dart';

/// Where the iOS hybrid player sends a source before asking AVFoundation (see [routeFor]).
enum EngineRoute {
  /// AVPlayer if AVFoundation says it can play it ([resolveEngine]), libmpv otherwise.
  avPlayerIfPlayable,

  /// libmpv straight away.
  mpv,
}

/// File extensions iOS plays itself: MP4, MOV, M4V, 3GP / 3G2, M4A, MP3, AAC, AC-3 / E-AC-3, WAV,
/// AIFF, CAF, FLAC and HLS playlists. Everything else (MKV, AVI, WebM, FLV, WMV, …) is libmpv's.
const Set<String> avPlayerExtensions = {
  'mp4', 'mov', 'm4v', '3gp', '3g2', 'm4a', 'mp3', 'aac', 'ac3', 'eac3', 'ec3', 'wav', 'aif', 'aiff', 'aifc', //
  'caf', 'flac', 'm3u8', //
};

/// Containers the native engine (dovo_player's own readers for Matroska / WebM, MPEG-TS / M2TS,
/// MPEG program streams (`.mpg`, `.mpeg`, DVD `.vob`), AVI, FLV, Ogg, ASF / DVR-MS, MXF, WTV,
/// RealMedia, raw elementary streams and audio files, with Apple's hardware decoders and Dovo's
/// own) may play when it is on (docs/v1.2/player/NATIVE_ENGINE.md): local files and http(s) links.
/// The native probe decides per file (a codec without a decoder yet, an audio-only file while the
/// engine still needs a video track); whatever it refuses goes to libmpv as before. The formats iOS
/// plays itself ([avPlayerExtensions]: MP3, AAC, WAV, CAF…) stay with AVPlayer.
const Set<String> nativeEngineExtensions = {
  'mkv', 'webm', 'ts', 'm2ts', 'mts', 'm2t', 'avi', 'flv', 'ogv', 'asf', 'wmv', 'mpg', 'mpeg', 'vob', //
  // Broadcast, professional and Windows recordings.
  'mxf', 'wtv', 'dvr-ms', //
  // Raw elementary video streams.
  'h264', '264', 'avc', 'h265', 'hevc', '265', 'vvc', '266', 'ivf', 'obu', 'y4m', 'm2v', 'mpv', //
  'vc1', 'rcv', 'h263', '263', //
  // Other video formats with readers or decoders of their own.
  'rm', 'rmvb', 'dv', 'bik', 'bk2', 'smk', //
  // Audio files and raw audio streams AVPlayer doesn't take.
  'dts', 'mlp', 'thd', 'w64', 'rf64', 'ogg', 'oga', //
  'opus', 'wma', 'ra', 'amr', 'awb', 'ape', 'wv', 'tta', 'mpc', 'dsf', 'dff', 'at3', 'oma', 'aa3', //
  // Virtual multi-clip archive sequences played seamlessly as one timeline.
  'dovomerge',
  ...discExtensions,
};

/// Unencrypted discs the native engine plays through their own navigation (its Blu-ray playlist
/// reader and DVD title sets): a disc image (`.iso`, UDF), a Blu-ray `BDMV/index.bdmv` and a DVD
/// `VIDEO_TS/VIDEO_TS.IFO` (a disc copied into a folder opens through these; see
/// `LibraryRepository.discEntryPath`). The native side also takes the disc's folder itself.
const Set<String> discExtensions = {'iso', 'bdmv', 'ifo'};

/// MP4 / QuickTime and audio files AVPlayer plays itself; with the native engine on, one AVPlayer refuses
/// (DTS, TrueHD, FLAC, Opus or PCM sound, MPEG-2 or VP9 video, …) goes to the native engine's own
/// MP4 reader before libmpv. They still route to AVPlayer first ([routeFor]); [nativeFallbackFor]
/// tells the native side it may take them over.
const Set<String> nativeFallbackExtensions = {
  'mp4', 'm4v', 'mov', '3gp', '3g2', 'mp3', 'aac', 'ac3', 'eac3', 'ec3', 'wav', 'aif', 'aiff', 'aifc', 'caf', 'flac', //
};

/// Whether [source] may fall back from AVPlayer to the native engine (an MP4 / MOV file or link
/// while [nativeEngine] is on): `canPlay` then answers for the native engine when AVFoundation says
/// no, and `open` plays it natively instead of failing as unsupported.
bool nativeFallbackFor(MediaSource source, {required bool nativeEngine}) =>
    nativeEngine &&
    (source.httpHeaders?.isEmpty ?? true) &&
    nativeFallbackExtensions.contains(mediaExtension(source));

/// URL schemes AVPlayer opens. RTSP, RTMP and every other scheme are libmpv's.
const Set<String> _avPlayerNetworkSchemes = {'http', 'https'};

/// The lower-case extension of [source]'s file or URL path (no query, no fragment), or null.
String? mediaExtension(MediaSource source) {
  final path = switch (_schemeOf(source.uri)) {
    null => source.uri,
    'file' => Uri.tryParse(source.uri)?.path ?? source.uri,
    _ => Uri.tryParse(source.uri)?.path,
  };
  if (path == null) return null;
  final name = path.split('/').last;
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return null;
  return name.substring(dot + 1).toLowerCase();
}

/// Where [source] goes first: [EngineRoute.avPlayerIfPlayable] for a local file or an http(s) URL
/// whose path ends in an extension of [avPlayerExtensions] (HLS `.m3u8` included), else
/// [EngineRoute.mpv]. Sources with HTTP headers go to libmpv too: AVPlayer's open request carries
/// none. With [nativeEngine], a file or link of [nativeEngineExtensions] asks the native side first
/// too (its probe answers for the native engine).
EngineRoute routeFor(MediaSource source, {bool nativeEngine = false}) {
  if (source.httpHeaders?.isNotEmpty ?? false) return EngineRoute.mpv;
  final scheme = _schemeOf(source.uri);
  if (scheme != null && scheme != 'file' && !_avPlayerNetworkSchemes.contains(scheme)) return EngineRoute.mpv;
  if (scheme == null && !source.uri.startsWith('/')) return EngineRoute.mpv;
  final ext = mediaExtension(source);
  if (ext == null) return EngineRoute.mpv;
  if (avPlayerExtensions.contains(ext)) return EngineRoute.avPlayerIfPlayable;
  return nativeEngine && nativeEngineExtensions.contains(ext) ? EngineRoute.avPlayerIfPlayable : EngineRoute.mpv;
}

/// The engine for [route] once AVFoundation has answered whether the source is [playable].
PlaybackEngineKind resolveEngine(EngineRoute route, {required bool playable}) =>
    route == EngineRoute.avPlayerIfPlayable && playable ? PlaybackEngineKind.avPlayer : PlaybackEngineKind.mpv;

/// The URL AVPlayer opens for [source]: a `file://` URL for a local path, the URL itself for a
/// `file:` or http(s) URL, or null when AVPlayer can't open it at all.
String? avPlayerUrlFor(MediaSource source) {
  final scheme = _schemeOf(source.uri);
  if (scheme == null) return source.uri.startsWith('/') ? Uri.file(source.uri).toString() : null;
  if (scheme == 'file' || _avPlayerNetworkSchemes.contains(scheme)) return source.uri;
  return null;
}

/// Subtitle files libmpv loads next to a local file by itself (`sub-auto`). AVPlayer loads none,
/// so a file that has one plays on libmpv (the native engine loads them itself).
const Set<String> sidecarSubtitleExtensions = {'srt', 'ass', 'ssa', 'vtt', 'sub', 'idx', 'smi'};

/// The local file path of [source] (a plain path or a `file:` URL), or null for anything else.
String? localPathOf(MediaSource source) {
  final scheme = _schemeOf(source.uri);
  if (scheme == null) return source.uri.startsWith('/') ? source.uri : null;
  if (scheme != 'file') return null;
  final uri = Uri.tryParse(source.uri);
  if (uri == null) return null;
  try {
    return uri.toFilePath();
  } on UnsupportedError {
    return null;
  }
}

/// The folders libmpv searches for [mediaPath]'s sidecar subtitles: the file's own folder, then
/// each of [subFilePaths] (`sub-file-paths`, relative to that folder unless absolute).
List<String> sidecarSubtitleDirs(String mediaPath, List<String> subFilePaths) {
  final slash = mediaPath.lastIndexOf('/');
  final dir = slash <= 0 ? '/' : mediaPath.substring(0, slash);
  final base = dir == '/' ? '' : dir;
  return [
    dir,
    for (final p in subFilePaths)
      if (p.isNotEmpty) p.startsWith('/') ? p : '$base/$p',
  ];
}

/// Whether libmpv, with `sub-auto` set to [subAuto], loads the file named [candidate] as a sidecar
/// subtitle of the media file named [mediaName] (case-insensitive, like libmpv):
/// - `exact`: the same stem, optionally with a language suffix (`movie.srt`, `movie.en.srt`);
/// - `fuzzy`: a name that contains the media file's stem;
/// - `all`: any subtitle file;
/// - `no` (or anything else): none.
bool isSidecarSubtitle(String mediaName, String candidate, {String subAuto = 'fuzzy'}) {
  final dot = candidate.lastIndexOf('.');
  if (dot <= 0 || dot == candidate.length - 1) return false;
  if (!sidecarSubtitleExtensions.contains(candidate.substring(dot + 1).toLowerCase())) return false;
  final subStem = candidate.substring(0, dot).toLowerCase();
  final mediaDot = mediaName.lastIndexOf('.');
  final stem = (mediaDot > 0 ? mediaName.substring(0, mediaDot) : mediaName).toLowerCase();
  if (stem.isEmpty) return false;
  return switch (subAuto) {
    'exact' => subStem == stem || subStem.startsWith('$stem.'),
    'fuzzy' => subStem.contains(stem),
    'all' => true,
    _ => false,
  };
}

/// The AVPlayer layer gravity for a view transform's aspect override: `fill` stretches, `cover`
/// crops, a ratio (`16:9`, `4:3`, `2.35:1`) stretches too (the player's viewport sizes the surface
/// to that ratio), and no override fits (`aspect`).
String avGravityFor(VideoTransform transform) => switch (transform.aspectOverride) {
      'fill' => 'fill',
      'cover' => 'cover',
      final String ratio when parseAspectRatio(ratio) != null => 'fill',
      _ => 'aspect',
    };

/// Width over height for an aspect override such as `16:9` or `2.35:1`, or null (no override,
/// `fill`, `cover`, or anything unreadable).
double? parseAspectRatio(String? value) {
  if (value == null) return null;
  final parts = value.split(':');
  if (parts.length != 2) return null;
  final w = double.tryParse(parts[0]), h = double.tryParse(parts[1]);
  if (w == null || h == null || w <= 0 || h <= 0) return null;
  return w / h;
}

/// The lower-case URL scheme of [uri], or null for a plain path.
String? _schemeOf(String uri) {
  final m = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.\-]*):').firstMatch(uri);
  // A single letter is a Windows drive (C:\…), not a scheme.
  if (m == null || m[1]!.length < 2) return null;
  return m[1]!.toLowerCase();
}

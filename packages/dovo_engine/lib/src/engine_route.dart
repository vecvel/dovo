import 'package:dovo_domain/dovo_domain.dart';

/// Where the iOS hybrid player sends a source before asking AVFoundation (see [routeFor]).
enum EngineRoute {
  /// AVPlayer if AVFoundation says it can play it ([resolveEngine]), libmpv otherwise.
  avPlayerIfPlayable,

  /// libmpv straight away.
  mpv,
}

/// File extensions iOS plays itself: MP4, MOV, M4V, M4A, MP3, AAC, WAV, CAF and HLS playlists.
/// Everything else (MKV, AVI, WebM, FLV, WMV, …) is libmpv's.
const Set<String> avPlayerExtensions = {'mp4', 'mov', 'm4v', 'm4a', 'mp3', 'aac', 'wav', 'caf', 'm3u8'};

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
/// none.
EngineRoute routeFor(MediaSource source) {
  if (source.httpHeaders?.isNotEmpty ?? false) return EngineRoute.mpv;
  final scheme = _schemeOf(source.uri);
  if (scheme != null && scheme != 'file' && !_avPlayerNetworkSchemes.contains(scheme)) return EngineRoute.mpv;
  if (scheme == null && !source.uri.startsWith('/')) return EngineRoute.mpv;
  final ext = mediaExtension(source);
  return ext != null && avPlayerExtensions.contains(ext) ? EngineRoute.avPlayerIfPlayable : EngineRoute.mpv;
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

/// The AVPlayer layer gravity for a view transform's aspect override: `fill` stretches, `cover`
/// crops, everything else fits (`aspect`).
String avGravityFor(VideoTransform transform) => switch (transform.aspectOverride) {
      'fill' => 'fill',
      'cover' => 'cover',
      _ => 'aspect',
    };

/// The lower-case URL scheme of [uri], or null for a plain path.
String? _schemeOf(String uri) {
  final m = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.\-]*):').firstMatch(uri);
  // A single letter is a Windows drive (C:\…), not a scheme.
  if (m == null || m[1]!.length < 2) return null;
  return m[1]!.toLowerCase();
}

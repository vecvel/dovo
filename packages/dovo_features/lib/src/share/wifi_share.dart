// OWNER: SHR-03, SHR-04, SHR-06
//
// Share on Wi-Fi (docs/v1.2/BUILD_PLAN.md §1C): the port the app implements, and the controllers
// of the three parts: sharing what plays (host), the Nearby list (join), and Watch together (a
// viewer following the host's playback). Local network only; nothing is shared until the person
// starts a share. The port is null where the platform has no share server (the feature hides).

import 'dart:async';
import 'dart:typed_data';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../controllers/player_controller.dart';
import '../controllers/providers.dart';
import '../more/profile_controller.dart' show profileProvider;

/// The platform's share server, Nearby browser and Watch together connection.
abstract class WifiSharePort {
  /// Raw events: `nearby` {shares}, `joinRequest` {id, name}, `joinExpired` {id}, `viewers`
  /// {viewers}, `viewerRequest` {action, position, viewer}.
  Stream<Map<String, Object?>> get events;

  /// Starts sharing the file at [path]; the browser link, or null without a local network.
  Future<String?> start({
    required String path,
    required String title,
    required Duration duration,
    required String hostName,
    required bool viewerControl,
  });

  /// Stops the share.
  Future<void> stop();

  /// The host's playback, for viewers who watch together.
  Future<void> updatePlayback({required bool playing, required Duration position, required double rate});

  /// The host's answer to join request [id].
  Future<void> answerJoin(String id, {required bool allow});

  /// Ends viewer [id]'s access.
  Future<void> removeViewer(String id);

  /// Whether viewers may play, pause and seek for everyone.
  Future<void> setViewerControl(bool allowed);

  /// Starts listing the shares on the network.
  Future<void> startBrowsing();

  /// Stops listing shares.
  Future<void> stopBrowsing();

  /// Asks the host of share [id] to let [name] watch; null when declined, timed out or unreachable.
  Future<WifiShareJoin?> join(String id, {required String name});

  /// A QR code of [text] as PNG bytes.
  Future<Uint8List?> qrPng(String text);

  /// The host's events (`state` maps) for the viewer at [base]; ends when the share ends.
  Stream<Map<String, Object?>> follow(String base);

  /// The host's clock (ms) as seen from here: the host's reading and the local round trip.
  Future<({int hostMs, int sentMs, int receivedMs})> clock(String base);

  /// A viewer's request to play, pause or seek for everyone (when the host allows it).
  Future<void> request(String base, {required String action, required Duration position});
}

/// What an allowed join returns.
class WifiShareJoin {
  const WifiShareJoin({required this.base, required this.file, required this.title, required this.duration});

  /// The viewer's own base URL (ends in "/").
  final String base;

  /// The file's path below [base].
  final String file;
  final String title;
  final Duration duration;

  /// The URL the player opens.
  String get playUrl => '$base$file';

  /// Builds the join from the platform's answer.
  static WifiShareJoin? fromMap(Map<String, Object?>? map) {
    final base = map?['base'], file = map?['file'];
    if (base is! String || file is! String) return null;
    return WifiShareJoin(
      base: base,
      file: file,
      title: map?['title'] as String? ?? '',
      duration: Duration(milliseconds: (map?['durationMs'] as num?)?.toInt() ?? 0),
    );
  }
}

/// A share found on the network.
class NearbyShare {
  const NearbyShare({required this.id, required this.host, required this.title, required this.duration});

  final String id;
  final String host;
  final String title;
  final Duration duration;
}

/// Someone watching the share.
class ShareViewer {
  const ShareViewer({required this.id, required this.name, required this.browser, required this.following});

  final String id;
  final String name;

  /// In a web browser (else in Dovo).
  final bool browser;

  /// Watching together (connected to the host's playback).
  final bool following;
}

/// A nearby Dovo device asking to watch.
class ShareJoinRequest {
  const ShareJoinRequest({required this.id, required this.name});

  final String id;
  final String name;
}

/// The platform's share port; null hides Share on Wi-Fi.
final wifiSharePortProvider = Provider<WifiSharePort?>((ref) => null);

/// The name shares and joins show for this device: the profile's name, else "iPhone".
final wifiShareDeviceNameProvider = Provider<String>((ref) {
  final name = ref.watch(profileProvider).valueOrNull?.name.trim() ?? '';
  return name.isEmpty ? 'iPhone' : name;
});

// ---------------------------------------------------------------------------------------------
// Sharing (host)
// ---------------------------------------------------------------------------------------------

/// The share in progress.
class WifiShareState {
  const WifiShareState({
    this.link,
    this.title,
    this.media,
    this.viewers = const [],
    this.viewerControl = false,
    this.starting = false,
    this.nearbyAvailable = true,
  });

  /// The browser link (and the QR code's text); null while not sharing.
  final String? link;
  final String? title;

  /// What is shared.
  final MediaRef? media;
  final List<ShareViewer> viewers;
  final bool viewerControl;
  final bool starting;

  /// Whether nearby Dovo devices can find the share (false when iOS doesn't allow local network
  /// discovery: the link and QR code still work).
  final bool nearbyAvailable;

  /// Whether a share is on.
  bool get active => link != null;

  WifiShareState copyWith({
    String? link,
    String? title,
    MediaRef? media,
    List<ShareViewer>? viewers,
    bool? viewerControl,
    bool? starting,
    bool? nearbyAvailable,
  }) =>
      WifiShareState(
        link: link ?? this.link,
        title: title ?? this.title,
        media: media ?? this.media,
        viewers: viewers ?? this.viewers,
        viewerControl: viewerControl ?? this.viewerControl,
        starting: starting ?? this.starting,
        nearbyAvailable: nearbyAvailable ?? this.nearbyAvailable,
      );
}

/// Shares what plays with people on the same Wi-Fi and keeps them in step with the player.
class WifiShareController extends StateNotifier<WifiShareState> {
  WifiShareController(this._port, this._ref) : super(const WifiShareState()) {
    _events = _port?.events.listen(_onEvent);
  }

  final WifiSharePort? _port;
  final Ref _ref;
  StreamSubscription<Map<String, Object?>>? _events;
  ProviderSubscription<PlayerState>? _player;
  Timer? _tick;
  final _requests = StreamController<ShareJoinRequest>.broadcast();
  final _expired = StreamController<String>.broadcast();
  PlaybackStatus? _lastStatus;
  double? _lastSpeed;
  Duration _lastPosition = Duration.zero;

  /// Join requests as they arrive (the app asks its person to allow or decline).
  Stream<ShareJoinRequest> get joinRequests => _requests.stream;

  /// Join requests that timed out before an answer (their prompt closes).
  Stream<String> get expiredRequests => _expired.stream;

  /// Whether [media] can be shared: a file on this device, with the share server present.
  bool canShare(MediaRef? media) => _port != null && media != null && !media.isRemote;

  /// Starts sharing [media]; false when there is no local network (or it can't be shared).
  Future<bool> start(MediaRef media) async {
    final port = _port;
    if (port == null || media.isRemote) return false;
    if (state.active) await stop();
    state = WifiShareState(starting: true, media: media, title: media.title, viewerControl: state.viewerControl);
    final link = await port.start(
      path: media.pathOrUri,
      title: media.title,
      duration: media.duration,
      hostName: _ref.read(wifiShareDeviceNameProvider),
      viewerControl: state.viewerControl,
    );
    if (!mounted) return false;
    if (link == null) {
      state = const WifiShareState();
      return false;
    }
    state = state.copyWith(link: link, starting: false);
    _followPlayer();
    return true;
  }

  /// Stops sharing: viewers lose access and the share leaves the network.
  Future<void> stop() async {
    _player?.close();
    _player = null;
    _tick?.cancel();
    _tick = null;
    final control = state.viewerControl;
    state = WifiShareState(viewerControl: control);
    await _port?.stop();
  }

  Future<void> setViewerControl(bool allowed) async {
    state = state.copyWith(viewerControl: allowed);
    await _port?.setViewerControl(allowed);
  }

  Future<void> removeViewer(ShareViewer viewer) => _port?.removeViewer(viewer.id) ?? Future.value();

  Future<void> answer(ShareJoinRequest request, {required bool allow}) =>
      _port?.answerJoin(request.id, allow: allow) ?? Future.value();

  /// Sends the player's state on every change of play/pause, speed or a jump, and every 2 s.
  void _followPlayer() {
    final player = _ref.read(playerControllerProvider.notifier);
    _push(_ref.read(playerControllerProvider), player);
    _player = _ref.listen<PlayerState>(playerControllerProvider, (previous, next) {
      final jumped = (next.position - _lastPosition).abs() > const Duration(seconds: 2);
      if (next.status != _lastStatus || next.speed != _lastSpeed || jumped) _push(next, player);
      _lastPosition = next.position;
    });
    _tick = Timer.periodic(const Duration(seconds: 2), (_) => _push(_ref.read(playerControllerProvider), player));
  }

  void _push(PlayerState s, PlayerController player) {
    if (!state.active) return;
    _lastStatus = s.status;
    _lastSpeed = s.speed;
    _lastPosition = s.position;
    unawaited(_port?.updatePlayback(playing: s.isPlaying, position: player.currentPosition, rate: s.speed));
  }

  void _onEvent(Map<String, Object?> event) {
    switch (event['type']) {
      case 'link':
        final link = event['link'];
        if (link is String && state.active) state = state.copyWith(link: link);
      case 'nearbyUnavailable':
        if (state.active) state = state.copyWith(nearbyAvailable: false);
      case 'joinRequest':
        final id = event['id'], name = event['name'];
        if (id is String && state.active) _requests.add(ShareJoinRequest(id: id, name: name as String? ?? 'Dovo'));
      case 'joinExpired':
        final id = event['id'];
        if (id is String) _expired.add(id);
      case 'viewers':
        final list = event['viewers'];
        if (list is! List || !state.active) return;
        state = state.copyWith(viewers: [
          for (final v in list.whereType<Map>())
            ShareViewer(
              id: v['id'] as String? ?? '',
              name: v['name'] as String? ?? '',
              browser: v['kind'] == 'browser',
              following: v['following'] == true,
            ),
        ]);
      case 'viewerRequest':
        if (!state.active || !state.viewerControl) return;
        final player = _ref.read(playerControllerProvider.notifier);
        switch (event['action']) {
          case 'play':
            unawaited(player.play());
          case 'pause':
            unawaited(player.pause());
          case 'seek':
            final ms = (event['position'] as num?)?.toInt() ?? -1;
            if (ms >= 0) unawaited(player.seek(Duration(milliseconds: ms), mode: SeekMode.exact));
        }
    }
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    _player?.close();
    _tick?.cancel();
    unawaited(_requests.close());
    unawaited(_expired.close());
    if (state.active) unawaited(_port?.stop());
    super.dispose();
  }
}

/// The share in progress (one per app).
final wifiShareProvider = StateNotifierProvider<WifiShareController, WifiShareState>(
  (ref) => WifiShareController(ref.watch(wifiSharePortProvider), ref),
);

// ---------------------------------------------------------------------------------------------
// Nearby (join)
// ---------------------------------------------------------------------------------------------

/// The shares on the network while something shows the Nearby list.
class NearbySharesController extends StateNotifier<List<NearbyShare>> {
  NearbySharesController(this._port) : super(const []) {
    final port = _port;
    if (port == null) return;
    _events = port.events.listen((event) {
      if (event['type'] != 'nearby') return;
      final list = event['shares'];
      if (list is! List) return;
      state = [
        for (final s in list.whereType<Map>())
          NearbyShare(
            id: s['id'] as String? ?? '',
            host: s['host'] as String? ?? '',
            title: s['title'] as String? ?? '',
            duration: Duration(milliseconds: (s['durationMs'] as num?)?.toInt() ?? 0),
          ),
      ];
    });
    unawaited(port.startBrowsing());
  }

  final WifiSharePort? _port;
  StreamSubscription<Map<String, Object?>>? _events;

  @override
  void dispose() {
    unawaited(_events?.cancel());
    unawaited(_port?.stopBrowsing());
    super.dispose();
  }
}

/// The Nearby list (browses only while watched).
final nearbySharesProvider = StateNotifierProvider.autoDispose<NearbySharesController, List<NearbyShare>>(
  (ref) => NearbySharesController(ref.watch(wifiSharePortProvider)),
);

// ---------------------------------------------------------------------------------------------
// Watch together (viewer)
// ---------------------------------------------------------------------------------------------

/// Following a host's playback.
class WatchTogetherState {
  const WatchTogetherState({this.host, this.join, this.following = false, this.connected = false, this.control = false});

  final String? host;
  final WifiShareJoin? join;

  /// Whether this player follows the host.
  final bool following;
  final bool connected;

  /// Whether the host lets viewers play, pause and seek for everyone.
  final bool control;

  /// Whether a joined share is on (following or not).
  bool get joined => join != null;
}

/// Keeps this player in step with the host: same position (within [tolerance]), play/pause and
/// speed, from the host's events and clock.
class WatchTogetherController extends StateNotifier<WatchTogetherState> {
  WatchTogetherController(this._port, this._ref) : super(const WatchTogetherState());

  /// How far the player may drift before it seeks to the host.
  static const tolerance = Duration(milliseconds: 400);

  final WifiSharePort? _port;
  final Ref _ref;
  StreamSubscription<Map<String, Object?>>? _events;
  ProviderSubscription<PlayerState>? _player;
  Timer? _tick;
  Timer? _clockTimer;
  final _clock = Stopwatch()..start();
  int _offsetMs = 0;
  Map<String, Object?>? _last;
  DateTime _applyUntil = DateTime.fromMillisecondsSinceEpoch(0);

  /// Starts following the share joined as [join] from [host].
  Future<void> start(WifiShareJoin join, {required String host}) async {
    final port = _port;
    if (port == null) return;
    await leave();
    state = WatchTogetherState(host: host, join: join, following: true);
    await _syncClock();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) => unawaited(_syncClock()));
    _events = port.follow(join.base).listen(
      (event) {
        _last = event;
        state = WatchTogetherState(
          host: state.host,
          join: state.join,
          following: state.following,
          connected: true,
          control: event['control'] == true,
        );
        _apply();
      },
      onError: (Object _) => _disconnected(),
      onDone: _disconnected,
    );
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _apply());
    _player = _ref.listen<PlayerState>(playerControllerProvider, _onPlayer);
  }

  /// Follows the host again after watching alone.
  void rejoin() {
    if (!state.joined) return;
    state = WatchTogetherState(host: state.host, join: state.join, following: true, connected: state.connected, control: state.control);
    _apply();
  }

  /// Watches alone: the player stops following, the share stays joined (rejoin follows again).
  void watchAlone() {
    if (!state.joined) return;
    state = WatchTogetherState(host: state.host, join: state.join, following: false, connected: state.connected, control: state.control);
  }

  /// Stops following (the video keeps playing from the host's file).
  Future<void> leave() async {
    await _events?.cancel();
    _events = null;
    _player?.close();
    _player = null;
    _tick?.cancel();
    _clockTimer?.cancel();
    _last = null;
    state = const WatchTogetherState();
  }

  Future<void> _syncClock() async {
    final port = _port, base = state.join?.base;
    if (port == null || base == null) return;
    int? best, bestRtt;
    for (var i = 0; i < 5; i++) {
      final sent = _clock.elapsedMilliseconds;
      try {
        final reading = await port.clock(base);
        final received = _clock.elapsedMilliseconds;
        final rtt = received - sent;
        if (bestRtt == null || rtt < bestRtt) {
          bestRtt = rtt;
          best = reading.hostMs - (sent + received) ~/ 2;
        }
      } catch (_) {
        break;
      }
    }
    if (best != null) _offsetMs = best;
  }

  /// Where the host is now (from its last event and the clock offset).
  Duration? hostPosition() {
    final s = _last;
    if (s == null) return null;
    final position = (s['position'] as num?)?.toInt() ?? 0;
    final at = (s['at'] as num?)?.toInt() ?? 0;
    final rate = (s['rate'] as num?)?.toDouble() ?? 1;
    final playing = s['playing'] == true;
    final hostNow = _clock.elapsedMilliseconds + _offsetMs;
    final elapsed = playing ? ((hostNow - at).clamp(0, 1 << 31) * rate).round() : 0;
    return Duration(milliseconds: position + elapsed);
  }

  void _apply() {
    final s = _last;
    if (s == null || !state.following) return;
    final player = _ref.read(playerControllerProvider.notifier);
    final current = _ref.read(playerControllerProvider);
    final target = hostPosition();
    if (target == null) return;
    _applyUntil = DateTime.now().add(const Duration(milliseconds: 600));
    if ((player.currentPosition - target).abs() > tolerance) {
      unawaited(player.seek(target, mode: SeekMode.exact));
    }
    final rate = (s['rate'] as num?)?.toDouble() ?? 1;
    if ((current.speed - rate).abs() > 0.001) unawaited(player.setSpeed(rate));
    final playing = s['playing'] == true;
    if (playing && !current.isPlaying) unawaited(player.play());
    if (!playing && current.isPlaying) unawaited(player.pause());
  }

  /// A change the person made (not one we applied): asks the host, or watches alone.
  void _onPlayer(PlayerState? previous, PlayerState next) {
    if (!state.following || previous == null || DateTime.now().isBefore(_applyUntil)) return;
    final toggled = previous.isPlaying != next.isPlaying;
    final jumped = (next.position - previous.position).abs() > const Duration(seconds: 2);
    if (!toggled && !jumped) return;
    final port = _port, base = state.join?.base;
    if (state.control && port != null && base != null) {
      final action = jumped ? 'seek' : (next.isPlaying ? 'play' : 'pause');
      unawaited(port.request(base, action: action, position: next.position));
    } else {
      state = WatchTogetherState(host: state.host, join: state.join, following: false, connected: state.connected, control: state.control);
    }
  }

  void _disconnected() {
    if (!mounted || !state.joined) return;
    state = WatchTogetherState(host: state.host, join: state.join, following: false, connected: false, control: state.control);
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    _player?.close();
    _tick?.cancel();
    _clockTimer?.cancel();
    super.dispose();
  }
}

/// Watch together for this device (one joined share at a time).
final watchTogetherProvider = StateNotifierProvider<WatchTogetherController, WatchTogetherState>(
  (ref) => WatchTogetherController(ref.watch(wifiSharePortProvider), ref),
);

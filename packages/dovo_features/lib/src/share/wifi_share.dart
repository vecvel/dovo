// OWNER: SHR-03, SHR-04, SHR-06, SHR-09
//
// Share on Wi-Fi (docs/v1.2/BUILD_PLAN.md §1C, ENGINE_TODO §3B): the port the app implements, and
// the controllers of the three parts: sharing (host: what plays, a photo or an album, a document,
// or a selection from the Home), the Nearby list (join), and Watch together (a viewer following
// the host's playback of one shared video). Local network only; nothing is shared until the person
// starts a share. The port is null where the platform has no share server (the feature hides).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_data/domain.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../controllers/player_controller.dart';
import '../controllers/providers.dart';
import '../more/profile/profile_controller.dart' show profileProvider;
import '../player/player_options.dart' show playerBackgroundAudioProvider;
import '../player/player_system_port.dart' show playerSystemPortProvider;
import 'wifi_share_items.dart';

/// The platform's share server, Nearby browser, Watch together connection and downloads.
abstract class WifiSharePort {
  /// Raw events: `nearby` {shares}, `joinRequest` {id, name}, `joinExpired` {id}, `viewers`
  /// {viewers}, `viewerRequest` {action, position, viewer}.
  Stream<Map<String, Object?>> get events;

  /// Starts sharing [items] as [title]; the browser link, or null without a local network.
  Future<String?> start({
    required List<WifiShareItem> items,
    required String title,
    required String hostName,
    required bool viewerControl,
    bool watchTogether = false,
  });

  /// Enables or disables Watch together on the running share while keeping files shared.
  Future<void> setWatchTogether(bool active) async {}

  /// Downloads [url] (a shared item) to [destination], resuming a part an earlier try left;
  /// [onProgress] gets the bytes so far and the total; [cancelled] is asked as it goes. Throws
  /// [WifiShareDownloadException].
  Future<void> download(
    String url,
    String destination, {
    void Function(int received, int? total)? onProgress,
    bool Function()? cancelled,
  });

  /// Stops the share.
  Future<void> stop();

  /// Asks for permission to post the "Sharing paused" note; completes once the person has answered
  /// (at once when they already have).
  Future<void> askForNotes();

  /// Shows the running share outside the app (the Live Activity, and the note when it pauses):
  /// [viewers] connected; [awake] when something keeps Dovo running after it leaves the screen
  /// (sound playing), so the share doesn't pause.
  Future<void> showStatus({required String title, required int viewers, required bool awake});

  /// Takes the share's Live Activity away.
  Future<void> hideStatus();

  /// Stop taps on the share's Live Activity.
  Stream<void> get stopRequests;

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

/// Why a download of a shared item stopped.
enum WifiShareDownloadFailure { network, server, disk, cancelled }

/// A download of a shared item that stopped.
class WifiShareDownloadException implements Exception {
  const WifiShareDownloadException(this.reason);

  final WifiShareDownloadFailure reason;

  @override
  String toString() => 'WifiShareDownloadException(${reason.name})';
}

/// What an allowed join returns: the viewer's base URL and the shared items.
class WifiShareJoin {
  const WifiShareJoin({
    required this.base,
    required this.title,
    required this.items,
    this.host = '',
    this.watchTogether = false,
  });

  /// The viewer's own base URL (ends in "/").
  final String base;
  final String title;

  /// The host's name for itself.
  final String host;
  final List<SharedItem> items;

  /// Whether the host is actively playing this single video in Watch together mode.
  final bool watchTogether;

  /// One shared video: it plays directly in Dovo's player.
  bool get isSingleVideo => items.length == 1 && items.single.kind == SharedKind.video;

  /// The URL the player opens for a single video.
  String get playUrl => items.first.url(base);

  /// A single video's length.
  Duration get duration => items.first.duration;

  /// Builds the join from the platform's answer.
  static WifiShareJoin? fromMap(Map<String, Object?>? map) {
    final base = map?['base'];
    if (base is! String || base.isEmpty) return null;
    final items = [
      for (final raw in (map?['items'] as List?) ?? const <Object?>[])
        if (SharedItem.fromMap(raw) case final item?) item,
    ];
    if (items.isEmpty) return null;
    return WifiShareJoin(
      base: base,
      title: map?['title'] as String? ?? '',
      host: map?['host'] as String? ?? '',
      items: items,
      watchTogether: map?['watch'] == true,
    );
  }
}

/// A share found on the network.
class NearbyShare {
  const NearbyShare({
    required this.id,
    required this.host,
    required this.title,
    required this.duration,
    this.kind,
    this.count = 1,
  });

  final String id;
  final String host;
  final String title;
  final Duration duration;

  /// The one kind of a single item; null for a set of items.
  final SharedKind? kind;

  /// How many items it shares.
  final int count;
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
  final name = ref.watch(profileProvider).value?.name.trim() ?? '';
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
    this.items = const [],
    this.sourceKeys = const [],
    this.viewers = const [],
    this.viewerControl = false,
    this.starting = false,
    this.nearbyAvailable = true,
  });

  /// The browser link (and the QR code's text); null while not sharing.
  final String? link;
  final String? title;

  /// What plays, when the player shares it (Watch together follows the player).
  final MediaRef? media;

  /// The shared files.
  final List<WifiShareItem> items;

  /// Stable source keys of the library items that started this share (used to reuse the active
  /// share when the user taps Share on Wi-Fi on the same selection/photo/document again).
  final List<String> sourceKeys;
  final List<ShareViewer> viewers;
  final bool viewerControl;
  final bool starting;

  /// Whether nearby Dovo devices can find the share (false when iOS doesn't allow local network
  /// discovery: the link and QR code still work).
  final bool nearbyAvailable;

  /// Whether a share is on.
  bool get active => link != null;

  /// One video that plays here: viewers can watch it together.
  bool get watchTogether => media != null;

  /// Whether this share already serves the exact same [other] items in order.
  bool matchesItems(List<WifiShareItem> other) {
    if (items.length != other.length) return false;
    for (var i = 0; i < items.length; i++) {
      if (items[i] != other[i]) return false;
    }
    return true;
  }

  /// Whether this share already serves the exact same [keys] in order.
  bool matchesSources(List<String> keys) {
    if (sourceKeys.isEmpty || sourceKeys.length != keys.length) return false;
    for (var i = 0; i < sourceKeys.length; i++) {
      if (sourceKeys[i] != keys[i]) return false;
    }
    return true;
  }

  WifiShareState copyWith({
    String? link,
    List<ShareViewer>? viewers,
    bool? viewerControl,
    bool? starting,
    bool? nearbyAvailable,
    bool clearMedia = false,
  }) =>
      WifiShareState(
        link: link ?? this.link,
        title: title,
        media: clearMedia ? null : media,
        items: items,
        sourceKeys: sourceKeys,
        viewers: viewers ?? this.viewers,
        viewerControl: viewerControl ?? this.viewerControl,
        starting: starting ?? this.starting,
        nearbyAvailable: nearbyAvailable ?? this.nearbyAvailable,
      );
}

/// Shares files with people on the same Wi-Fi; a video shared from the player keeps them in step
/// with it (Watch together).
class WifiShareController extends Notifier<WifiShareState> {
  WifiShareController([this._overridePort, this._hasOverridePort = false]);

  final WifiSharePort? _overridePort;
  final bool _hasOverridePort;
  late final WifiSharePort? _port =
      _hasOverridePort ? _overridePort : ref.watch(wifiSharePortProvider);
  StreamSubscription<Map<String, Object?>>? _events;
  ProviderSubscription<PlayerState>? _player;
  Timer? _tick;
  final _requests = StreamController<ShareJoinRequest>.broadcast();
  final _expired = StreamController<String>.broadcast();
  PlaybackStatus? _lastStatus;
  double? _lastSpeed;
  Duration _lastPosition = Duration.zero;
  Directory? _scratch;
  bool _activeShare = false;
  StreamSubscription<void>? _stops;
  ProviderSubscription<bool>? _playing;

  /// Counts starts and stops: a start that resumes after a later start or a stop finds it moved on
  /// and leaves the state alone (a Stop sharing tapped while a start was still on its way stays).
  int _epoch = 0;

  /// What the Live Activity shows now, so it is only told about changes.
  ({String title, int viewers, bool awake})? _status;

  @override
  WifiShareState build() {
    unawaited(_events?.cancel());
    _events = _port?.events.listen(_onEvent);
    unawaited(_stops?.cancel());
    _stops = _port?.stopRequests.listen((_) {
      if (state.active) unawaited(stop());
    });
    listenSelf((_, __) => _report());
    ref.onDispose(_disposeController);
    return const WifiShareState();
  }

  /// Whether Dovo keeps running when it leaves the screen: sound plays, and either background play
  /// is on or the shared video plays here for the people watching together.
  bool _awake() {
    final playing = ref.read(playerControllerProvider).isPlaying;
    if (!playing || !ref.read(playerSystemPortProvider).supportsBackgroundAudio) return false;
    return state.watchTogether || ref.read(playerBackgroundAudioProvider);
  }

  /// Tells the platform how the share stands (the Live Activity and the pause note).
  void _report() {
    final port = _port;
    if (port == null || !ref.mounted) return;
    if (!state.active) {
      if (_status != null) {
        _status = null;
        unawaited(port.hideStatus());
      }
      return;
    }
    final status = (title: state.title ?? '', viewers: state.viewers.length, awake: _awake());
    if (status == _status) return;
    _status = status;
    unawaited(port.showStatus(title: status.title, viewers: status.viewers, awake: status.awake));
  }

  /// Whether the controller's provider is still mounted.
  bool get isMounted => ref.mounted;

  /// Join requests as they arrive (the app asks its person to allow or decline).
  Stream<ShareJoinRequest> get joinRequests => _requests.stream;

  /// Join requests that timed out before an answer (their prompt closes).
  Stream<String> get expiredRequests => _expired.stream;

  /// Whether Share on Wi-Fi is available here (the platform has the share server).
  bool get available => _port != null;

  /// Whether [media] can be shared: a file on this device, with the share server present.
  bool canShare(MediaRef? media) => _port != null && media != null && !media.isRemote;

  /// Starts sharing [media] from the player; false when there is no local network (or it can't
  /// be shared), null when a stop or another start came first. Reuses the active share if it
  /// already shares [media].
  Future<bool?> start(MediaRef media) async {
    if (media.isRemote) return false;
    if (state.active && state.watchTogether && state.media?.pathOrUri == media.pathOrUri) {
      return true;
    }
    final started = await _start([WifiShareItem.ofMedia(media)], title: media.title, media: media);
    if (started == true) _followPlayer();
    return started;
  }

  /// Starts sharing [items] as [title]; [scratch] (copies made for the share) is deleted when the
  /// share stops. Reuses the active share when [items] (or [sourceKeys]) already match it. Answers
  /// as [start] does.
  Future<bool?> startItems(
    List<WifiShareItem> items, {
    String? title,
    Directory? scratch,
    List<String> sourceKeys = const [],
  }) async {
    if (state.active && !state.watchTogether && (state.matchesSources(sourceKeys) || state.matchesItems(items))) {
      await _deleteQuietly(scratch);
      return true;
    }
    final started = await _start(items, title: title ?? wifiShareTitleOf(items), scratch: scratch, sourceKeys: sourceKeys);
    if (started != true) await _deleteQuietly(scratch);
    return started;
  }

  Future<bool?> _start(
    List<WifiShareItem> items, {
    required String title,
    MediaRef? media,
    Directory? scratch,
    List<String> sourceKeys = const [],
  }) async {
    final port = _port;
    if (port == null || items.isEmpty) return false;
    final epoch = ++_epoch;
    // iOS's notification prompt comes before the share sheet opens, never over it (a tap on Stop
    // sharing under it was lost). Whatever the answer, the share starts.
    await port.askForNotes().catchError((Object _) {});
    if (!ref.mounted) return false;
    if (epoch != _epoch) return null;
    if (state.active) await _end();
    if (!ref.mounted) return false;
    if (epoch != _epoch) return null;
    state = WifiShareState(
      starting: true,
      media: media,
      items: items,
      sourceKeys: sourceKeys,
      title: title,
      viewerControl: state.viewerControl,
    );
    final link = await port.start(
      items: items,
      title: title,
      hostName: ref.read(wifiShareDeviceNameProvider),
      viewerControl: state.viewerControl,
      watchTogether: media != null,
    );
    if (!ref.mounted) return false;
    // Stopped meanwhile (that stop ended this server too) or replaced by a newer start.
    if (epoch != _epoch) return null;
    if (link == null) {
      state = WifiShareState(viewerControl: state.viewerControl);
      return false;
    }
    _scratch = scratch;
    _activeShare = true;
    _playing?.close();
    _playing = ref.listen<bool>(playerControllerProvider.select((p) => p.isPlaying), (_, __) => _report());
    state = state.copyWith(link: link, starting: false);
    return true;
  }

  /// Stops sharing: viewers lose access and the share leaves the network. A start still on its
  /// way ends here too.
  Future<void> stop() {
    _epoch++;
    return _end();
  }

  Future<void> _end() async {
    _activeShare = false;
    _playing?.close();
    _playing = null;
    _stopFollowing();
    final control = state.viewerControl;
    state = WifiShareState(viewerControl: control);
    await _port?.stop();
    final scratch = _scratch;
    _scratch = null;
    await _deleteQuietly(scratch);
  }

  void _stopFollowing() {
    _player?.close();
    _player = null;
    _tick?.cancel();
    _tick = null;
  }

  static Future<void> _deleteQuietly(Directory? dir) async {
    try {
      if (dir != null && await dir.exists()) await dir.delete(recursive: true);
    } on FileSystemException {
      // The system clears its temporary folder.
    }
  }

  Future<void> setViewerControl(bool allowed) async {
    state = state.copyWith(viewerControl: allowed);
    await _port?.setViewerControl(allowed);
  }

  Future<void> removeViewer(ShareViewer viewer) => _port?.removeViewer(viewer.id) ?? Future.value();

  Future<void> answer(ShareJoinRequest request, {required bool allow}) =>
      _port?.answerJoin(request.id, allow: allow) ?? Future.value();

  /// Sends the player's state on every change of play/pause, speed or a jump, and every 2 s.
  /// If the host stops playing or switches away from the shared video, Watch together turns off
  /// cleanly while keeping the file share alive so viewers aren't frozen.
  /// Ends Watch together (for instance when the host leaves the player) while keeping shared files online.
  void detachWatchTogether() {
    if (!state.active || !state.watchTogether) return;
    _stopFollowing();
    state = state.copyWith(clearMedia: true);
    unawaited(_port?.setWatchTogether(false));
  }

  void _followPlayer() {
    final player = ref.read(playerControllerProvider.notifier);
    _push(ref.read(playerControllerProvider), player);
    _player = ref.listen<PlayerState>(playerControllerProvider, (previous, next) {
      if (state.active && state.watchTogether && next.currentMediaRef?.pathOrUri != state.media?.pathOrUri) {
        detachWatchTogether();
        return;
      }
      final jumped = (next.position - _lastPosition).abs() > const Duration(seconds: 2);
      if (next.status != _lastStatus || next.speed != _lastSpeed || jumped) _push(next, player);
      _lastPosition = next.position;
    });
    _tick = Timer.periodic(const Duration(seconds: 2), (_) => _push(ref.read(playerControllerProvider), player));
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
        if (!state.active || !state.viewerControl || !state.watchTogether) return;
        final player = ref.read(playerControllerProvider.notifier);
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

  void _disposeController() {
    unawaited(_events?.cancel());
    unawaited(_stops?.cancel());
    _playing?.close();
    _player?.close();
    _tick?.cancel();
    if (_status != null) unawaited(_port?.hideStatus());
    unawaited(_requests.close());
    unawaited(_expired.close());
    if (_activeShare) {
      _activeShare = false;
      unawaited(_port?.stop());
    }
    unawaited(_deleteQuietly(_scratch));
  }
}

/// The share in progress (one per app).
final wifiShareProvider = NotifierProvider<WifiShareController, WifiShareState>(
  WifiShareController.new,
);

// ---------------------------------------------------------------------------------------------
// Nearby (join)
// ---------------------------------------------------------------------------------------------

/// The shares on the network while something shows the Nearby list.
class NearbySharesController extends Notifier<List<NearbyShare>> {
  NearbySharesController([this._overridePort, this._hasOverridePort = false]);

  final WifiSharePort? _overridePort;
  final bool _hasOverridePort;
  late final WifiSharePort? _port =
      _hasOverridePort ? _overridePort : ref.watch(wifiSharePortProvider);
  StreamSubscription<Map<String, Object?>>? _events;

  @override
  List<NearbyShare> build() {
    ref.onDispose(() {
      unawaited(_events?.cancel());
      unawaited(_port?.stopBrowsing());
    });
    final port = _port;
    if (port != null) {
      unawaited(_events?.cancel());
      _events = port.events.listen((event) {
        if (event['type'] != 'nearby' || !ref.mounted) return;
        final list = event['shares'];
        if (list is! List) return;
        state = [
          for (final s in list.whereType<Map>())
            NearbyShare(
              id: s['id'] as String? ?? '',
              host: s['host'] as String? ?? '',
              title: s['title'] as String? ?? '',
              duration: Duration(milliseconds: (s['durationMs'] as num?)?.toInt() ?? 0),
              kind: SharedKind.parse(s['kind']),
              count: (s['count'] as num?)?.toInt() ?? 1,
            ),
        ];
      });
      unawaited(port.startBrowsing());
    }
    return const [];
  }
}

/// The Nearby list (browses only while watched).
final nearbySharesProvider = NotifierProvider.autoDispose<NearbySharesController, List<NearbyShare>>(
  NearbySharesController.new,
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
class WatchTogetherController extends Notifier<WatchTogetherState> {
  WatchTogetherController([this._overridePort, this._hasOverridePort = false]);

  /// How far the player may drift before it seeks to the host.
  static const tolerance = Duration(milliseconds: 400);

  final WifiSharePort? _overridePort;
  final bool _hasOverridePort;
  late final WifiSharePort? _port =
      _hasOverridePort ? _overridePort : ref.watch(wifiSharePortProvider);
  StreamSubscription<Map<String, Object?>>? _events;
  ProviderSubscription<PlayerState>? _player;
  Timer? _tick;
  Timer? _clockTimer;
  final _clock = Stopwatch()..start();
  int _offsetMs = 0;
  Timer? _retry;

  /// Tries made since the host was lost, and whether the player followed it then.
  int _retries = 0;
  bool _followAgain = false;


  @override
  WatchTogetherState build() {
    ref.onDispose(_disposeController);
    return const WatchTogetherState();
  }
  Map<String, Object?>? _last;
  DateTime _applyUntil = DateTime.fromMillisecondsSinceEpoch(0);

  /// Starts following the share joined as [join] from [host]. When [join.watchTogether] is false
  /// (a standalone video shared from Home/Files rather than an active player), keeps the share
  /// joined for Save to Dovo without subscribing to Watch together or pausing/seeking playback.
  Future<void> start(WifiShareJoin join, {required String host}) async {
    final port = _port;
    if (port == null) return;
    await leave();
    if (!join.watchTogether) {
      state = WatchTogetherState(host: host, join: join);
      return;
    }
    state = WatchTogetherState(host: host, join: join, following: true);
    await _syncClock();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) => unawaited(_syncClock()));
    _listen(port, join);
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _apply());
    _player = ref.listen<PlayerState>(playerControllerProvider, _onPlayer);
  }

  /// Follows the host's events; a drop (the host's phone left Dovo or the Wi-Fi) tries again.
  void _listen(WifiSharePort port, WifiShareJoin join) {
    _events = port.follow(join.base).listen(
      (event) {
        if (event['watch'] == false) {
          unawaited(_endFollowKeepJoin());
          return;
        }
        _last = event;
        final resumed = _retries > 0;
        _retries = 0;
        state = WatchTogetherState(
          host: state.host,
          join: state.join,
          following: state.following || (resumed && _followAgain),
          connected: true,
          control: event['control'] == true,
        );
        if (resumed) unawaited(_syncClock());
        _apply();
      },
      onError: (Object _) => _disconnected(),
      onDone: _disconnected,
    );
  }

  Future<void> _endFollowKeepJoin() async {
    _retry?.cancel();
    _retries = 0;
    await _events?.cancel();
    _events = null;
    _player?.close();
    _player = null;
    _tick?.cancel();
    _clockTimer?.cancel();
    _last = null;
    if (!ref.mounted || !state.joined) return;
    final join = state.join!;
    state = WatchTogetherState(
      host: state.host,
      join: WifiShareJoin(base: join.base, title: join.title, host: join.host, items: join.items, watchTogether: false),
    );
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
    _retry?.cancel();
    _retries = 0;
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
    final player = ref.read(playerControllerProvider.notifier);
    final current = ref.read(playerControllerProvider);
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
    if (!ref.mounted || !state.joined) return;
    if (_retries == 0) _followAgain = state.following;
    state = WatchTogetherState(host: state.host, join: state.join, following: false, connected: false, control: state.control);
    final port = _port, join = state.join;
    final delays = ref.read(watchTogetherReconnectDelaysProvider);
    if (port == null || join == null || !join.watchTogether || _retries >= delays.length) return;
    _events = null;
    _retry?.cancel();
    _retry = Timer(delays[_retries++], () {
      if (!ref.mounted || state.join != join || state.connected) return;
      _listen(port, join);
    });
  }

  void _disposeController() {
    _retry?.cancel();
    unawaited(_events?.cancel());
    _player?.close();
    _tick?.cancel();
    _clockTimer?.cancel();
  }
}

/// The waits between tries to reach a lost Watch together host: about ten minutes in all (the
/// host's phone may be locked a while; its share carries on when Dovo is open there again).
final watchTogetherReconnectDelaysProvider = Provider<List<Duration>>((ref) => [
      const Duration(seconds: 2),
      const Duration(seconds: 3),
      const Duration(seconds: 5),
      for (var i = 0; i < 20; i++) const Duration(seconds: 10),
      for (var i = 0; i < 20; i++) const Duration(seconds: 20),
    ]);

/// Watch together for this device (one joined share at a time).
final watchTogetherProvider = NotifierProvider<WatchTogetherController, WatchTogetherState>(
  WatchTogetherController.new,
);

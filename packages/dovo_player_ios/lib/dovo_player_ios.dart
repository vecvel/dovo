// OWNER: HYB-01
//
// dovo_player_ios: the native iOS playback engine of the hybrid player (docs/v1.2/player/
// HYBRID_PLAYER.md). Only dovo_playback and the app root import this library.

/// AVPlayer for what iOS plays itself, with Picture in Picture and AirPlay: the Pigeon API, the
/// video surface and the AirPlay route button.
library;

export 'src/airplay_button.dart' show AirPlayButton;
export 'src/av_player_surface.dart' show AvPlayerSurface;
export 'src/pigeon/avplayer_api.g.dart'
    show
        AvCanPlayResult,
        AvChapterMsg,
        AvOpenRequest,
        AvPlayerFlutterApi,
        AvPlayerHostApi,
        AvStateMsg,
        AvTrackMsg,
        RewrapRequest,
        RewrapResult,
        AvAudioFilterMsg,
        AvVideoAdjustMsg,
        AvSubtitleStyleMsg;
export 'src/wifi_share_channel.dart' show AvWifiShareChannel;
export 'src/view_types.dart' show airPlayButtonViewType, avPlayerSurfaceViewType, avPlayerGravities;

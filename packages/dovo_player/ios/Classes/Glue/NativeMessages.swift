// Converts between the Flutter messages and the media engine's own player values.

import DovoMediaEngine

extension NativePlayerOpenRequest {
  init(_ m: AvOpenRequest) {
    self.init(autoplay: m.autoplay, volume: m.volume, muted: m.muted, rate: m.rate, startMs: m.startMs)
  }
}

extension AvCanPlayResult {
  init(_ v: NativePlayerCanPlay) {
    self.init(playable: v.playable, hasVideo: v.hasVideo, hasAudio: v.hasAudio, reason: v.reason)
  }
}

extension AvTrackMsg {
  init(_ v: NativePlayerTrack) {
    self.init(
      id: v.id,
      kind: v.kind,
      selected: v.selected,
      title: v.title,
      language: v.language,
      languageName: v.languageName,
      channelLayout: v.channelLayout,
      isForced: v.isForced,
      characteristics: v.characteristics
    )
  }
}

extension AvMediaInfoMsg {
  init(_ v: NativePlayerMediaInfo) {
    self.init(container: v.container, videoCodec: v.videoCodec, audioCodec: v.audioCodec, audioChannels: v.audioChannels,
              audioSampleRate: v.audioSampleRate, colorSpace: v.colorSpace, primaries: v.primaries, transfer: v.transfer,
              bitDepth: v.bitDepth, decoder: v.decoder, fps: v.fps, videoBitrateKbps: v.videoBitrateKbps,
              audioBitrateKbps: v.audioBitrateKbps, droppedFrames: v.droppedFrames)
  }
}

extension AvStateMsg {
  init(_ v: NativePlayerState) {
    self.init(playerId: v.playerId, status: v.status, positionMs: v.positionMs, durationMs: v.durationMs,
              bufferedMs: v.bufferedMs, rate: v.rate, volume: v.volume, muted: v.muted, width: v.width, height: v.height,
              isLive: v.isLive, pipPossible: v.pipPossible, pipActive: v.pipActive,
              externalPlaybackActive: v.externalPlaybackActive, externalRouteName: v.externalRouteName,
              tracks: v.tracks.map(AvTrackMsg.init), errorCode: v.errorCode, errorMessage: v.errorMessage,
              info: v.info.map(AvMediaInfoMsg.init),
              chapters: v.chapters?.map { AvChapterMsg(startMs: $0.startMs, title: $0.title) })
  }
}

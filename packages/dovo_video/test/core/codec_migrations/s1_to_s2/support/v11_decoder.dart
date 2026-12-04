// OWNER: AIS-04
//
// A frozen copy of the 1.1.x project body decoder (`_Decoder` of
// `lib/src/core/codec/project_json.dart` as shipped on the v1.1 line, branch `editor-wip`), kept as a
// test fixture for ARCH v1.2 V2-V17: a 1.1.x app must open a schema-2 document read-only without
// failing, ignoring every schema-2 key (rich cue and track fields, the reserved `ph`, `bt`, `e`
// and `lane`). Changes from the shipped code: the class name, this header, and enum lists that
// 1.2.0 widened (`CueOrigin` gained `translated`) are the 1.1.x lists ([_v11CueOrigins]), since the
// copy compiles against today's model. Otherwise the body is verbatim, so do not "fix" it when the
// live decoder evolves.

import 'package:dovo_data/files.dart';
import 'package:dovo_video/core/codec.dart';
import 'package:dovo_video/core/eval.dart' show ProjectOpenWarning;
import 'package:dovo_video/core/model.dart';
import 'package:dovo_render/plan.dart';

/// `CueOrigin` as 1.1.x knew it.
const List<CueOrigin> _v11CueOrigins = [CueOrigin.manual, CueOrigin.imported, CueOrigin.generated];

/// Decodes [body] the way a 1.1.x build does.
ProjectDecodeResult decodeAsV11(Map<String, Object?> body) {
  final d = V11Decoder();
  final project = d.project(body);
  return ProjectDecodeResult(project, d.warnings());
}

/// One decode run: field readers plus the warning tally.
final class V11Decoder {
  // (code, subject) → count, in first-seen order.
  final Map<(String, String), int> _tally = {};

  void _warn(String code, String subject) => _tally.update((code, subject), (n) => n + 1, ifAbsent: () => 1);

  List<ProjectOpenWarning> warnings() => [
        for (final e in _tally.entries)
          ProjectOpenWarning(e.key.$1, e.value == 1 ? e.key.$2 : '${e.key.$2} (${e.value}×)'),
      ];

  static String _clip(String s) => s.length <= 40 ? s : '${s.substring(0, 40)}…';

  // ---------------------------------------------------------------- root

  EditProject project(Map<String, Object?> j) {
    final tracks = <Track>[];
    for (final (i, raw) in _list(j['tracks'], 'tracks').indexed) {
      final t = track(_obj(raw, 'tracks[$i]'), 'tracks[$i]');
      if (t != null) tracks.add(t);
    }
    final markers = [
      for (final (i, raw) in _optList(j, 'markers', '').indexed) marker(_obj(raw, 'markers[$i]'), 'markers[$i]'),
    ];
    return EditProject(
      id: ProjectId(_str(j, 'id', '')),
      meta: meta(_obj(j['meta'], 'meta')),
      timeline: Timeline(
        settings: j['settings'] == null ? const ProjectSettings() : settings(_obj(j['settings'], 'settings')),
        tracks: tracks,
        markers: markers,
        revision: _optInt(j, 'rev', '') ?? 0,
      ),
      pool: j['pool'] == null ? MediaPool.empty : pool(_obj(j['pool'], 'pool')),
      view: j['view'] == null ? ViewState.initial : view(_obj(j['view'], 'view')),
      docRevision: _optInt(j, 'docRev', '') ?? 0,
    );
  }

  ProjectMeta meta(Map<String, Object?> j) {
    ProjectOrigin origin = ProjectOrigin.projects;
    final o = j['origin'];
    if (o != null) {
      final m = _obj(o, 'meta.origin');
      if (m.containsKey('player')) {
        origin = FromPlayerOrigin(
          quickHash: _str(m, 'player', 'meta.origin'),
          sizeBytes: _optInt(m, 'size', 'meta.origin') ?? 0,
          displayName: _optStr(m, 'name', 'meta.origin') ?? '',
        );
      } else {
        _warn(ProjectCodecWarnings.unknownVariant, 'meta.origin');
      }
    }
    return ProjectMeta(
      name: _str(j, 'name', 'meta'),
      createdAt: _date(j, 'created', 'meta'),
      updatedAt: _date(j, 'updated', 'meta'),
      origin: origin,
      editCount: _optInt(j, 'edits', 'meta') ?? 0,
    );
  }

  ProjectSettings settings(Map<String, Object?> j) {
    var canvas = const CanvasSpec();
    if (j['canvas'] != null) {
      final c = _obj(j['canvas'], 'settings.canvas');
      var aspect = AspectRatio.landscape16x9;
      if (c['aspect'] != null) {
        final a = _list(c['aspect'], 'settings.canvas.aspect');
        if (a.length != 2) throw const DocumentFormatException('expected [w, h]', 'settings.canvas.aspect');
        final w = _asInt(a[0], 'settings.canvas.aspect[0]');
        final h = _asInt(a[1], 'settings.canvas.aspect[1]');
        if (w <= 0 || h <= 0) throw const DocumentFormatException('aspect terms must be positive', 'settings.canvas.aspect');
        aspect = AspectRatio(w, h);
      }
      canvas = CanvasSpec(aspect: aspect, baseShortSide: _optInt(c, 'short', 'settings.canvas') ?? 1080);
    }
    var background = BackgroundSpec.black;
    if (j['bg'] != null) {
      final b = _obj(j['bg'], 'settings.bg');
      if (b.containsKey('solid')) {
        background = SolidBackground(_color(_str(b, 'solid', 'settings.bg'), 'settings.bg.solid'));
      } else if (b.containsKey('blur')) {
        background = BlurOfMainBackground(_dbl(b, 'blur', 0, 'settings.bg'));
      } else {
        _warn(ProjectCodecWarnings.unknownVariant, 'settings.bg');
      }
    }
    return ProjectSettings(
      canvas: canvas,
      frameRate: j['fps'] == null ? FrameRate.fps30 : _rate(j['fps'], 'settings.fps'),
      background: background,
      audioSampleRate: _optInt(j, 'sampleRate', 'settings') ?? 48000,
    );
  }

  ViewState view(Map<String, Object?> j) => ViewState(
        playhead: _optInt(j, 'playhead', 'view') ?? 0,
        pixelsPerSecond: _dbl(j, 'pps', 0, 'view'),
        scrollTimeUs: _optInt(j, 'scrollT', 'view') ?? 0,
        scrollLanePx: _dbl(j, 'scrollY', 0, 'view'),
        rippleEnabled: _bool(j, 'ripple', true, 'view'),
        snappingEnabled: _bool(j, 'snap', true, 'view'),
        followMode: _optEnum(PlayheadFollowMode.values, j['follow'], 'view.follow'),
        lastExportPresetId: _optStr(j, 'exportPreset', 'view'),
      );

  Marker marker(Map<String, Object?> j, String p) => Marker(
        id: MarkerId(_str(j, 'id', p)),
        time: _int(j, 'time', p),
        name: _optStr(j, 'name', p) ?? '',
        colorIndex: _optInt(j, 'color', p) ?? 0,
        note: _optStr(j, 'note', p),
      );

  // ---------------------------------------------------------------- tracks

  Track? track(Map<String, Object?> j, String p) {
    final kindName = _str(j, 'kind', p);
    final kind = _byName(TrackKind.values, kindName);
    if (kind == null) {
      _warn(ProjectCodecWarnings.unknownTrackDropped, 'kind "${_clip(kindName)}"');
      return null;
    }
    final items = <TimelineItem>[];
    for (final (i, raw) in _optList(j, 'items', p).indexed) {
      final item = this.item(_obj(raw, '$p.items[$i]'), '$p.items[$i]');
      if (item != null) items.add(item);
    }
    final transitions = <Transition>[
      for (final (i, raw) in _optList(j, 'tx', p).indexed) transition(_obj(raw, '$p.tx[$i]'), '$p.tx[$i]'),
    ];
    return Track(
      id: TrackId(_str(j, 'id', p)),
      kind: kind,
      name: _optStr(j, 'name', p) ?? '',
      isMain: _bool(j, 'main', false, p),
      locked: _bool(j, 'locked', false, p),
      hidden: _bool(j, 'hidden', false, p),
      muted: _bool(j, 'muted', false, p),
      solo: _bool(j, 'solo', false, p),
      audioRole: _optEnum(AudioRole.values, j['role'], 'track.role'),
      subtitle: j['sub'] == null ? null : subtitleTrack(_obj(j['sub'], '$p.sub'), '$p.sub'),
      items: items,
      transitions: transitions,
      changedAt: _optInt(j, 'chg', p) ?? 0,
    );
  }

  Transition transition(Map<String, Object?> j, String p) => Transition(
        id: TransitionId(_str(j, 'id', p)),
        left: ItemId(_str(j, 'left', p)),
        right: ItemId(_str(j, 'right', p)),
        kind: _enum(TransitionKind.values, j['kind'], TransitionKind.fade, 'transition.kind', '$p.kind'),
        durationFrames: _int(j, 'frames', p),
        direction: _optEnum(TransitionDirection.values, j['dir'], 'transition.dir'),
      );

  SubtitleTrackData subtitleTrack(Map<String, Object?> j, String p) {
    var position = SubtitlePosition.bottom;
    final pos = j['pos'];
    if (pos is String) {
      switch (pos) {
        case 'bottom':
          break;
        case 'top':
          position = SubtitlePosition.top;
        default:
          _warn(ProjectCodecWarnings.unknownEnum, 'subtitle.pos: "${_clip(pos)}"');
      }
    } else if (pos != null) {
      final m = _obj(pos, '$p.pos');
      if (m.containsKey('y')) {
        position = CustomSubtitlePosition(_dbl(m, 'y', 0, '$p.pos'));
      } else {
        _warn(ProjectCodecWarnings.unknownVariant, 'subtitle.pos');
      }
    }
    return SubtitleTrackData(
      language: _optStr(j, 'lang', p),
      style: j['style'] == null ? const SubtitleStyle() : subtitleStyle(_obj(j['style'], '$p.style'), '$p.style'),
      position: position,
      burnIn: _bool(j, 'burnIn', true, p),
      provenance: j['prov'] == null ? null : provenance(_obj(j['prov'], '$p.prov'), '$p.prov'),
    );
  }

  SubtitleStyle subtitleStyle(Map<String, Object?> j, String p) => SubtitleStyle(
        fontFamily: _optStr(j, 'font', p) ?? 'figtree',
        fontSizePt: _dbl(j, 'size', 42, p),
        bold: _bool(j, 'bold', false, p),
        italic: _bool(j, 'italic', false, p),
        color: j['color'] == null ? 0xFFFFFFFF : _color(_str(j, 'color', p), '$p.color'),
        background: !j.containsKey('box')
            ? const BoxStyle()
            : (j['box'] == null ? null : box(_obj(j['box'], '$p.box'), '$p.box')),
        outline: j['outline'] == null ? null : stroke(_obj(j['outline'], '$p.outline'), '$p.outline'),
        shadow: j['shadow'] == null ? null : shadow(_obj(j['shadow'], '$p.shadow'), '$p.shadow'),
        maxLines: _optInt(j, 'maxLines', p) ?? 2,
        maxWidth: _dbl(j, 'maxWidth', 0.9, p),
        align: _enum(TextAlignH.values, j['align'], TextAlignH.center, 'subtitle.style.align', '$p.align'),
      );

  CaptionProvenance provenance(Map<String, Object?> j, String p) {
    var segmentation = const SegmentationSettings();
    if (j['segmentation'] != null) {
      final s = _obj(j['segmentation'], '$p.segmentation');
      final sp = '$p.segmentation';
      segmentation = SegmentationSettings(
        preset: _enum(SegmentationPreset.values, s['preset'], SegmentationPreset.standard, 'provenance.segmentation.preset', '$sp.preset'),
        maxLines: _optInt(s, 'maxLines', sp) ?? 0,
        maxCharsPerLine: _optInt(s, 'maxCharsPerLine', sp) ?? 0,
        maxCharsPerSecond: _dbl(s, 'maxCharsPerSecond', 0, sp),
      );
    }
    var scope = CaptionScopeData();
    if (j['scope'] != null) {
      final s = _obj(j['scope'], '$p.scope');
      final sp = '$p.scope';
      scope = CaptionScopeData(
        clips: [for (final id in _strings(s, 'clips', sp)) ItemId(id)],
        tracks: [for (final id in _strings(s, 'tracks', sp)) TrackId(id)],
        range: s['range'] == null ? null : _range(s['range'], '$sp.range'),
      );
    }
    return CaptionProvenance(
      generator: _str(j, 'generator', p),
      engineVersion: _str(j, 'engineVersion', p),
      modelId: _str(j, 'modelId', p),
      modelSha256: _str(j, 'modelSha256', p),
      language: _str(j, 'language', p),
      languageDetected: _bool(j, 'languageDetected', false, p),
      languageConfidence: _optDbl(j, 'languageConfidence', p),
      segmentation: segmentation,
      scope: scope,
      transcriptKeys: _strings(j, 'transcriptKeys', p),
      generatedAt: _date(j, 'generatedAt', p),
      schema: _optInt(j, 'schema', p) ?? 1,
    );
  }

  // ---------------------------------------------------------------- items

  TimelineItem? item(Map<String, Object?> j, String p) {
    final tag = _str(j, 't', p);
    switch (tag) {
      case 'clip':
        return clip(j, p);
      case 'text':
        return text(j, p);
      case 'cue':
        return cue(j, p);
    }
    _warn(ProjectCodecWarnings.unknownItemDropped, 'item tag "${_clip(tag)}"');
    return null;
  }

  MediaClip clip(Map<String, Object?> j, String p) => MediaClip(
        id: ItemId(_str(j, 'id', p)),
        start: _int(j, 'start', p),
        duration: _int(j, 'dur', p),
        link: _optLink(j, p),
        label: _optStr(j, 'label', p),
        media: MediaId(_str(j, 'media', p)),
        sourceIn: _optInt(j, 'in', p) ?? 0,
        speed: j['speed'] == null ? SpeedSpec.normal : speed(_obj(j['speed'], '$p.speed'), '$p.speed'),
        maintainPitch: _bool(j, 'pitch', true, p),
        reversed: _bool(j, 'reversed', false, p),
        audioStream: _optInt(j, 'stream', p),
        visual: j['visual'] == null ? null : visual(_obj(j['visual'], '$p.visual'), '$p.visual'),
        audio: j['audio'] == null ? AudioProps.unity : audio(_obj(j['audio'], '$p.audio'), '$p.audio'),
        detachedAudio: _bool(j, 'detached', false, p),
        keyframes: j['kf'] == null ? KeyframeSet.empty : keyframes(_obj(j['kf'], '$p.kf'), '$p.kf'),
      );

  TextItem text(Map<String, Object?> j, String p) => TextItem(
        id: ItemId(_str(j, 'id', p)),
        start: _int(j, 'start', p),
        duration: _int(j, 'dur', p),
        link: _optLink(j, p),
        label: _optStr(j, 'label', p),
        text: _str(j, 'text', p),
        style: j['style'] == null ? const TextStyleSpec() : textStyle(_obj(j['style'], '$p.style'), '$p.style'),
        animation: j['anim'] == null ? TextAnimation.none : animation(_obj(j['anim'], '$p.anim'), '$p.anim'),
        transform: j['xf'] == null ? Transform2D.identity : transform(_obj(j['xf'], '$p.xf'), '$p.xf'),
        keyframes: j['kf'] == null ? KeyframeSet.empty : keyframes(_obj(j['kf'], '$p.kf'), '$p.kf'),
      );

  SubtitleCue cue(Map<String, Object?> j, String p) => SubtitleCue(
        id: ItemId(_str(j, 'id', p)),
        start: _int(j, 'start', p),
        duration: _int(j, 'dur', p),
        link: _optLink(j, p),
        label: _optStr(j, 'label', p),
        text: _str(j, 'text', p),
        origin: _enum(_v11CueOrigins, j['origin'], CueOrigin.manual, 'cue.origin', '$p.origin'),
        editedAfterGeneration: _bool(j, 'edited', false, p),
      );

  LinkId? _optLink(Map<String, Object?> j, String p) {
    final s = _optStr(j, 'link', p);
    return s == null ? null : LinkId(s);
  }

  SpeedSpec speed(Map<String, Object?> j, String p) {
    if (j.containsKey('c')) return ConstantSpeed(_dbl(j, 'c', 1, p));
    if (j.containsKey('ramp')) {
      final points = <SpeedPoint>[];
      for (final (i, raw) in _list(j['ramp'], '$p.ramp').indexed) {
        final pt = _list(raw, '$p.ramp[$i]');
        if (pt.length != 2) throw DocumentFormatException('expected [x, y]', '$p.ramp[$i]');
        points.add(SpeedPoint(_asDouble(pt[0], '$p.ramp[$i][0]'), _asDouble(pt[1], '$p.ramp[$i][1]')));
      }
      return SpeedRamp(points, presetId: _optStr(j, 'preset', p));
    }
    _warn(ProjectCodecWarnings.unknownVariant, 'clip.speed');
    return SpeedSpec.normal;
  }

  VisualProps visual(Map<String, Object?> j, String p) {
    var crop = CropRect.full;
    if (j['crop'] != null) {
      final c = _list(j['crop'], '$p.crop');
      if (c.length != 4) throw DocumentFormatException('expected [l, t, r, b]', '$p.crop');
      crop = CropRect(
        left: _asDouble(c[0], '$p.crop[0]'),
        top: _asDouble(c[1], '$p.crop[1]'),
        right: _asDouble(c[2], '$p.crop[2]'),
        bottom: _asDouble(c[3], '$p.crop[3]'),
      );
    }
    var adjust = ColorAdjust.neutral;
    if (j['adj'] != null) {
      final a = _obj(j['adj'], '$p.adj');
      final ap = '$p.adj';
      adjust = ColorAdjust(
        exposure: _dbl(a, 'exposure', 0, ap),
        brightness: _dbl(a, 'brightness', 0, ap),
        contrast: _dbl(a, 'contrast', 0, ap),
        highlights: _dbl(a, 'highlights', 0, ap),
        shadows: _dbl(a, 'shadows', 0, ap),
        saturation: _dbl(a, 'saturation', 0, ap),
        temperature: _dbl(a, 'temperature', 0, ap),
        tint: _dbl(a, 'tint', 0, ap),
      );
    }
    var detail = DetailFx.none;
    if (j['detail'] != null) {
      final d = _obj(j['detail'], '$p.detail');
      final dp = '$p.detail';
      detail = DetailFx(sharpness: _dbl(d, 'sharpness', 0, dp), blur: _dbl(d, 'blur', 0, dp), vignette: _dbl(d, 'vignette', 0, dp));
    }
    LookRef? look;
    if (j['look'] != null) {
      final l = _obj(j['look'], '$p.look');
      final intensity = _dbl(l, 'i', 1, '$p.look');
      if (l.containsKey('builtin')) {
        look = BuiltinLook(_str(l, 'builtin', '$p.look'), intensity: intensity);
      } else if (l.containsKey('lut')) {
        look = ImportedLut(MediaId(_str(l, 'lut', '$p.look')), intensity: intensity);
      } else {
        _warn(ProjectCodecWarnings.unknownVariant, 'clip.visual.look');
      }
    }
    var chroma = ChromaKey.off;
    if (j['chroma'] != null) {
      final c = _obj(j['chroma'], '$p.chroma');
      final cp = '$p.chroma';
      chroma = ChromaKey(
        enabled: _bool(c, 'on', false, cp),
        color: c['color'] == null ? 0x00B140 : _rgb(_str(c, 'color', cp), '$cp.color'),
        similarity: _dbl(c, 'sim', 0.4, cp),
        smoothness: _dbl(c, 'smooth', 0.1, cp),
        spill: _dbl(c, 'spill', 0.3, cp),
      );
    }
    var mask = MaskSpec.none;
    if (j['mask'] != null) {
      final m = _obj(j['mask'], '$p.mask');
      final mp = '$p.mask';
      mask = MaskSpec(
        shape: _enum(MaskShape.values, m['shape'], MaskShape.none, 'clip.visual.mask.shape', '$mp.shape'),
        center: m['c'] == null ? const Vec2(0.5, 0.5) : _vec(m['c'], '$mp.c'),
        size: m['size'] == null ? const Vec2(0.6, 0.6) : _vec(m['size'], '$mp.size'),
        rotationDeg: _dbl(m, 'r', 0, mp),
        cornerRadius: _dbl(m, 'corner', 0, mp),
        feather: _dbl(m, 'feather', 0, mp),
        opacity: _dbl(m, 'op', 1, mp),
        invert: _bool(m, 'invert', false, mp),
      );
    }
    return VisualProps(
      transform: j['xf'] == null ? Transform2D.identity : transform(_obj(j['xf'], '$p.xf'), '$p.xf'),
      fit: _enum(FitMode.values, j['fit'], FitMode.fit, 'clip.visual.fit', '$p.fit'),
      crop: crop,
      adjust: adjust,
      detail: detail,
      look: look,
      chroma: chroma,
      mask: mask,
    );
  }

  Transform2D transform(Map<String, Object?> j, String p) => Transform2D(
        position: j['pos'] == null ? Vec2.zero : _vec(j['pos'], '$p.pos'),
        scale: _dbl(j, 's', 1, p),
        rotationDeg: _dbl(j, 'r', 0, p),
        flipH: _bool(j, 'flipH', false, p),
        flipV: _bool(j, 'flipV', false, p),
        opacity: _dbl(j, 'op', 1, p),
      );

  AudioProps audio(Map<String, Object?> j, String p) => AudioProps(
        volume: _dbl(j, 'vol', 1, p),
        muted: _bool(j, 'muted', false, p),
        fadeIn: _optInt(j, 'fadeIn', p) ?? 0,
        fadeOut: _optInt(j, 'fadeOut', p) ?? 0,
      );

  KeyframeSet keyframes(Map<String, Object?> j, String p) {
    if (j.isEmpty) return KeyframeSet.empty;
    final byChannel = <String, KeyframeTrack>{};
    for (final e in j.entries) {
      final cp = '$p.${e.key}';
      byChannel[e.key] = KeyframeTrack([
        for (final (i, raw) in _list(e.value, cp).indexed)
          () {
            final k = _list(raw, '$cp[$i]');
            if (k.length != 2) throw DocumentFormatException('expected [t, v]', '$cp[$i]');
            return Keyframe(_asInt(k[0], '$cp[$i][0]'), _asDouble(k[1], '$cp[$i][1]'));
          }(),
      ]);
    }
    return KeyframeSet(byChannel);
  }

  TextStyleSpec textStyle(Map<String, Object?> j, String p) => TextStyleSpec(
        fontFamily: _optStr(j, 'font', p) ?? 'figtree',
        fontSizePt: _dbl(j, 'size', 48, p),
        bold: _bool(j, 'bold', false, p),
        italic: _bool(j, 'italic', false, p),
        align: _enum(TextAlignH.values, j['align'], TextAlignH.center, 'text.style.align', '$p.align'),
        color: j['color'] == null ? 0xFFFFFFFF : _color(_str(j, 'color', p), '$p.color'),
        letterSpacing: _dbl(j, 'spacing', 0, p),
        lineHeight: _dbl(j, 'lineHeight', 1.2, p),
        maxWidth: _dbl(j, 'maxWidth', 0.9, p),
        background: j['box'] == null ? null : box(_obj(j['box'], '$p.box'), '$p.box'),
        stroke: j['stroke'] == null ? null : stroke(_obj(j['stroke'], '$p.stroke'), '$p.stroke'),
        shadow: j['shadow'] == null ? null : shadow(_obj(j['shadow'], '$p.shadow'), '$p.shadow'),
      );

  BoxStyle box(Map<String, Object?> j, String p) => BoxStyle(
        color: j['color'] == null ? 0xFF000000 : _color(_str(j, 'color', p), '$p.color'),
        opacity: _dbl(j, 'op', 0.6, p),
        paddingPt: _dbl(j, 'pad', 12, p),
        cornerRadiusPt: _dbl(j, 'radius', 8, p),
      );

  StrokeStyle stroke(Map<String, Object?> j, String p) => StrokeStyle(
        color: j['color'] == null ? 0xFF000000 : _color(_str(j, 'color', p), '$p.color'),
        widthPt: _dbl(j, 'width', 2, p),
      );

  ShadowStyle shadow(Map<String, Object?> j, String p) => ShadowStyle(
        color: j['color'] == null ? 0xFF000000 : _color(_str(j, 'color', p), '$p.color'),
        opacity: _dbl(j, 'op', 0.5, p),
        blurPt: _dbl(j, 'blur', 6, p),
        distancePt: _dbl(j, 'dist', 3, p),
        angleDeg: _dbl(j, 'angle', 90, p),
      );

  TextAnimation animation(Map<String, Object?> j, String p) => TextAnimation(
        inKind: _enum(TextAnimKind.values, j['in'], TextAnimKind.none, 'text.anim.in', '$p.in'),
        inDirection: _enum(TextSlideDirection.values, j['inDir'], TextSlideDirection.up, 'text.anim.inDir', '$p.inDir'),
        inDuration: _optInt(j, 'inDur', p) ?? 0,
        outKind: _enum(TextAnimKind.values, j['out'], TextAnimKind.none, 'text.anim.out', '$p.out'),
        outDirection:
            _enum(TextSlideDirection.values, j['outDir'], TextSlideDirection.down, 'text.anim.outDir', '$p.outDir'),
        outDuration: _optInt(j, 'outDur', p) ?? 0,
      );

  // ---------------------------------------------------------------- pool

  MediaPool pool(Map<String, Object?> j) {
    final assets = <MediaId, MediaAsset>{};
    for (final (i, raw) in _optList(j, 'assets', 'pool').indexed) {
      final a = asset(_obj(raw, 'pool.assets[$i]'), 'pool.assets[$i]');
      if (a != null) assets[a.id] = a;
    }
    return assets.isEmpty ? MediaPool.empty : MediaPool(assets);
  }

  MediaAsset? asset(Map<String, Object?> j, String p) {
    final kindName = _str(j, 'kind', p);
    final kind = _byName(MediaKind.values, kindName);
    if (kind == null) {
      _warn(ProjectCodecWarnings.unknownAssetDropped, 'kind "${_clip(kindName)}"');
      return null;
    }
    DerivedSpec? derived;
    if (j['derived'] != null) {
      final d = _obj(j['derived'], '$p.derived');
      final dp = '$p.derived';
      if (d.containsKey('reversed')) {
        derived = ReversedSpec(MediaId(_str(d, 'reversed', dp)), _range(d['range'], '$dp.range'), sourceQuickHash: _str(d, 'qh', dp));
      } else if (d.containsKey('still')) {
        derived = StillSpec(MediaId(_str(d, 'still', dp)), _int(d, 'at', dp), sourceQuickHash: _str(d, 'qh', dp));
      } else {
        _warn(ProjectCodecWarnings.unknownVariant, 'asset.derived');
      }
    }
    AssetStatus status = AssetStatus.ready;
    if (j['status'] != null) {
      final s = _obj(j['status'], '$p.status');
      if (s.containsKey('pending')) {
        status = PendingStatus(_str(s, 'pending', '$p.status'));
      } else if (s.containsKey('failed')) {
        status = FailedStatus(_str(s, 'failed', '$p.status'));
      } else {
        _warn(ProjectCodecWarnings.unknownVariant, 'asset.status');
      }
    }
    return MediaAsset(
      id: MediaId(_str(j, 'id', p)),
      kind: kind,
      displayName: _str(j, 'name', p),
      locator: locator(_obj(j['loc'], '$p.loc'), '$p.loc'),
      ownership: _enum(MediaOwnership.values, j['own'], MediaOwnership.external, 'asset.own', '$p.own'),
      fingerprint: fingerprint(_obj(j['fp'], '$p.fp'), '$p.fp'),
      probe: probe(_obj(j['probe'], '$p.probe'), '$p.probe', kind),
      origin: _enum(MediaOrigin.values, j['origin'], MediaOrigin.files, 'asset.origin', '$p.origin'),
      derived: derived,
      status: status,
      proxy: _enum(ProxyState.values, j['proxy'], ProxyState.none, 'asset.proxy', '$p.proxy'),
      addedAt: _date(j, 'added', p),
    );
  }

  MediaLocator locator(Map<String, Object?> j, String p) {
    if (j.containsKey('app')) {
      return AppRelativeLocator(
        _enum(AppRoot.values, j['app'], AppRoot.support, 'asset.loc.app', '$p.app'),
        _str(j, 'rel', p),
      );
    }
    if (j.containsKey('file')) return FileLocator(_str(j, 'file', p));
    if (j.containsKey('uri')) return ContentUriLocator(_str(j, 'uri', p));
    if (j.containsKey('bookmark')) return BookmarkLocator(_str(j, 'bookmark', p), lastKnownPath: _optStr(j, 'hint', p) ?? '');
    // An unknown locator kind cannot be resolved: the asset reads as missing and relink takes over.
    _warn(ProjectCodecWarnings.unknownVariant, 'asset.loc');
    return const FileLocator('');
  }

  MediaFingerprint fingerprint(Map<String, Object?> j, String p) => MediaFingerprint(
        sizeBytes: _int(j, 'size', p),
        quickHash: _str(j, 'qh', p),
        modifiedMs: _optInt(j, 'mtime', p),
        duration: _optInt(j, 'dur', p) ?? 0,
      );

  MediaProbe probe(Map<String, Object?> j, String p, MediaKind assetKind) => MediaProbe(
        kind: _enum(MediaKind.values, j['kind'], assetKind, 'asset.probe.kind', '$p.kind'),
        duration: _optInt(j, 'dur', p) ?? 0,
        hasVideo: _bool(j, 'video', false, p),
        hasAudio: _bool(j, 'audio', false, p),
        width: _optInt(j, 'w', p),
        height: _optInt(j, 'h', p),
        rotation: _optInt(j, 'rot', p) ?? 0,
        nominalFrameRate: j['fps'] == null ? null : _rate(j['fps'], '$p.fps'),
        nominalFps: _optDbl(j, 'avgFps', p),
        variableFrameRate: _bool(j, 'vfr', false, p),
        container: _optStr(j, 'container', p),
        videoCodec: _optStr(j, 'vcodec', p),
        audioCodec: _optStr(j, 'acodec', p),
        audioStreams: _optInt(j, 'streams', p) ?? 0,
        channels: _optInt(j, 'ch', p),
        sampleRate: _optInt(j, 'sr', p),
        bitDepth: _optInt(j, 'bits', p),
        transfer: _enum(ColorTransfer.values, j['transfer'], ColorTransfer.sdr, 'asset.probe.transfer', '$p.transfer'),
        sizeBytes: _optInt(j, 'size', p) ?? 0,
        editable: _bool(j, 'editable', true, p),
        issues: _strings(j, 'issues', p),
      );

  // ---------------------------------------------------------------- enums

  static T? _byName<T extends Enum>(List<T> values, String name) {
    for (final v in values) {
      if (v.name == name) return v;
    }
    return null;
  }

  /// [raw] as a value of [values]; absent → [def]; unknown → [def] plus an `unknownEnum` warning
  /// naming [field] (a path pattern without indices) and the value.
  T _enum<T extends Enum>(List<T> values, Object? raw, T def, String field, String p) {
    if (raw == null) return def;
    if (raw is! String) throw DocumentFormatException('expected a string', p);
    final v = _byName(values, raw);
    if (v != null) return v;
    _warn(ProjectCodecWarnings.unknownEnum, '$field: "${_clip(raw)}"');
    return def;
  }

  /// Like [_enum] for nullable fields whose default is null.
  T? _optEnum<T extends Enum>(List<T> values, Object? raw, String field) {
    if (raw == null) return null;
    if (raw is! String) throw DocumentFormatException('expected a string', field);
    final v = _byName(values, raw);
    if (v == null) _warn(ProjectCodecWarnings.unknownEnum, '$field: "${_clip(raw)}"');
    return v;
  }

  // ---------------------------------------------------------------- primitives

  static String _at(String p, String k) => p.isEmpty ? k : '$p.$k';

  static Map<String, Object?> _obj(Object? raw, String p) {
    if (raw is Map<String, Object?>) return raw;
    if (raw is Map) return raw.cast<String, Object?>();
    throw DocumentFormatException('expected an object', p);
  }

  static List<Object?> _list(Object? raw, String p) {
    if (raw is List<Object?>) return raw;
    if (raw is List) return raw.cast<Object?>();
    throw DocumentFormatException('expected an array', p);
  }

  static List<Object?> _optList(Map<String, Object?> j, String k, String p) =>
      j[k] == null ? const [] : _list(j[k], _at(p, k));

  static List<String> _strings(Map<String, Object?> j, String k, String p) {
    if (j[k] == null) return const [];
    final path = _at(p, k);
    return [
      for (final (i, e) in _list(j[k], path).indexed) e is String ? e : throw DocumentFormatException('expected a string', '$path[$i]'),
    ];
  }

  static int _asInt(Object? v, String p) {
    if (v is int) return v;
    if (v is double && v.isFinite && v == v.truncateToDouble()) return v.toInt();
    throw DocumentFormatException('expected an integer', p);
  }

  static double _asDouble(Object? v, String p) {
    if (v is num) return v.toDouble();
    throw DocumentFormatException('expected a number', p);
  }

  static int _int(Map<String, Object?> j, String k, String p) => _asInt(j[k], _at(p, k));

  static int? _optInt(Map<String, Object?> j, String k, String p) => j[k] == null ? null : _asInt(j[k], _at(p, k));

  static double _dbl(Map<String, Object?> j, String k, double def, String p) =>
      j[k] == null ? def : _asDouble(j[k], _at(p, k));

  static double? _optDbl(Map<String, Object?> j, String k, String p) => j[k] == null ? null : _asDouble(j[k], _at(p, k));

  static bool _bool(Map<String, Object?> j, String k, bool def, String p) {
    final v = j[k];
    if (v == null) return def;
    if (v is bool) return v;
    throw DocumentFormatException('expected a boolean', _at(p, k));
  }

  static String _str(Map<String, Object?> j, String k, String p) {
    final v = j[k];
    if (v is String) return v;
    throw DocumentFormatException('expected a string', _at(p, k));
  }

  static String? _optStr(Map<String, Object?> j, String k, String p) => j[k] == null ? null : _str(j, k, p);

  static DateTime _date(Map<String, Object?> j, String k, String p) {
    final d = DateTime.tryParse(_str(j, k, p));
    if (d == null) throw DocumentFormatException('expected an ISO-8601 time', _at(p, k));
    return d.toUtc();
  }

  static Vec2 _vec(Object? raw, String p) {
    final v = _list(raw, p);
    if (v.length != 2) throw DocumentFormatException('expected [x, y]', p);
    return Vec2(_asDouble(v[0], '$p[0]'), _asDouble(v[1], '$p[1]'));
  }

  static TimeRange _range(Object? raw, String p) {
    final v = _list(raw, p);
    if (v.length != 2) throw DocumentFormatException('expected [start, end]', p);
    final s = _asInt(v[0], '$p[0]');
    final e = _asInt(v[1], '$p[1]');
    if (e < s) throw DocumentFormatException('range ends before it starts', p);
    return TimeRange(s, e);
  }

  static FrameRate _rate(Object? raw, String p) {
    if (raw is List) {
      if (raw.length != 2) throw DocumentFormatException('expected [num, den]', p);
      final n = _asInt(raw[0], '$p[0]');
      final d = _asInt(raw[1], '$p[1]');
      if (n <= 0 || d <= 0) throw DocumentFormatException('frame rate terms must be positive', p);
      return FrameRate(n, d);
    }
    final n = _asInt(raw, p);
    if (n <= 0) throw DocumentFormatException('frame rate must be positive', p);
    return FrameRate(n, 1);
  }

  static final RegExp _hexColor = RegExp(r'^#([0-9A-Fa-f]{6})([0-9A-Fa-f]{2})?$');

  /// ARGB int for `"#RRGGBBAA"` (`"#RRGGBB"` reads as opaque).
  static int _color(String s, String p) {
    final m = _hexColor.firstMatch(s);
    if (m == null) throw DocumentFormatException('expected "#RRGGBBAA"', p);
    final a = m[2] == null ? 0xFF : int.parse(m[2]!, radix: 16);
    return (a << 24) | int.parse(m[1]!, radix: 16);
  }

  /// RGB int for `"#RRGGBB"` (`"#RRGGBBAA"` keeps the high byte).
  static int _rgb(String s, String p) {
    final m = _hexColor.firstMatch(s);
    if (m == null) throw DocumentFormatException('expected "#RRGGBB"', p);
    final a = m[2] == null ? 0 : int.parse(m[2]!, radix: 16);
    return (a << 24) | int.parse(m[1]!, radix: 16);
  }
}

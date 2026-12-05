// OWNER: UX-32
// EXTENDED: AIS-21 (SRT/VTT file options, import mapping summary, translated labels; D-54, U18)
// EXTENDED: S5-W (the AIS-21 additions follow the rich-subtitles flag, `DOVO_AUTO_CAPTIONS`: with it
//   off the import reads the v1 cues, the result sheet lists no mapping, the export sheet shows no
//   option rows and every file is written with `SubtitleFileOptions.v1`, so the flow is 1.1's)
//
// SRT/VTT import and export (ux.md §10.9, ARCH §10.1, §12.4, §9.6).
//
// * Import: the Files picker (subtitle kind, one file) -> the bytes of the pick (a `file://` URI or
//   path through `StoreFs`, at most [SubtitleIo.maxBytes]; an app-owned temporary copy is removed
//   afterwards through `OwnedFileDeleter`) -> `SubtitleCodec.parse` in `Isolate.run` (the file's
//   extension is the format hint) -> the result sheet: how many captions were found, the encoding
//   when it is not UTF-8 (a Windows-1252 / Latin-1 fallback is a warning), stripped formatting
//   tags and ignored placement settings, and the skipped parts with their line numbers ("Line 88:
//   the timing isn't valid") -> New track (default; named after the file, language from a
//   `<name>.<bcp47>.srt` file name) or Replace track (an unlocked subtitle track; the selected one
//   by default) -> one core `ImportSubtitles` (one history entry). A file with no readable caption
//   shows the first bad line and only Close.
// * Export: the sheet picks the track (every subtitle track with captions, generated captions
//   included; the selected one by default), SRT or VTT, and Save to Files or Share. The file
//   `<project>.<bcp47>.srt|vtt` (`SubtitleCodec.suggestedFileName`) is written to
//   `<cache>/dovo/editor/work/subtitles-<token>/`, handed to `FileHandoff.saveToFiles` or
//   `share`, and its folder is deleted through `OwnedFileDeleter` afterwards (also any folder an
//   earlier export left behind).
// * [SubtitleIoEnvironment] holds the collaborators (picker, handoff, file system, deleter, work
//   folder, parser); `subtitleIoEnvironmentProvider` builds it from the wired runtime and tests
//   override it. The actions themselves live in `actions/bindings/subtitle_io_bindings.dart`.
// * 1.2.0 (AIS-21, AI_STUDIO_PLAN D-54 and U18): the import reads the codec's rich cues (plain text,
//   style spans, word timings) into the drafts, and the result sheet lists what was mapped (styles,
//   speakers, word timings). The file's speakers (SRT `NAME: ` prefix, VTT `<v Name>`) go into the
//   imported lanes' speaker tables and onto their cues in the import's history entry
//   ([SubtitleIo.speakerCommandFor], applied with the import's coalesce key). The export writes `SubtitleCodec.serializeRich` with
//   [SubtitleFileOptions] ("Keep basic styling", "Speaker names", "Karaoke timings" for VTT, "RTL
//   marks"), D-54 defaults resolved per track; with every option off the bytes equal v1's. A
//   translated track is labelled "<Language> (translated)" and exports under its own language
//   code (`<project>.<bcp47>.srt|vtt`).
//   [SubtitleFileOptionsView] (the option rows) is shared with the video export's side files
//   (`flows/export/export_sheet.dart`), which write through [SubtitleIo.fileBytesOf].

import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:dovo_data/files.dart';
import 'package:dovo_video/core/formats.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/ops.dart'
    show AssignSpeaker, CompositeCommand, EditCommand, ImportSubtitles, SetSpeakerDisplay, SetTrackSpeakers, SubtitleImportMode;
import 'package:dovo_video/core/store.dart' show ImportPolicy;
import 'package:dovo_render/dovo_render.dart'
    show FileHandoff, FileHandoffOutcome, MediaPickKind, MediaPickRequest, MediaPickSource, MediaPicker;
import 'package:dovo_render/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../app/editor_availability.dart' show EditorFlags; // EXTENDED: S5-W
import '../../app/editor_bootstrap.dart' show editorRuntimeProvider;
import '../../app/editor_providers.dart' show EditorNotConfiguredError, renderEngineProvider;
import '../../app/strings/captions_strings.dart' show CaptionsStrings;
import '../../app/strings/subtitle_file_strings.dart';
import '../../app/strings/subtitle_io_strings.dart';
import '../../app/strings/subtitle_strings.dart' show SubtitleStrings;
import 'subtitles_panel.dart' show SubtitlesPanelModel;

// =================================================================================================
// Environment
// =================================================================================================

/// Parses subtitle bytes ([hint] from the file extension).
typedef SubtitleParser = Future<SubtitleParseResult> Function(Uint8List bytes, SubtitleFormat? hint);

/// Reads the bytes of a picked file; null when Dart cannot read it (for example a `content://`
/// URI). Throws [SubtitleFileTooLarge] above [SubtitleIo.maxBytes].
typedef SubtitlePickReader = Future<Uint8List?> Function(PickedMedia picked);

/// The default [SubtitleParser]: `SubtitleCodec.parse` in `Isolate.run` (ARCH §18.1), inline when
/// the isolate cannot start.
Future<SubtitleParseResult> isolateSubtitleParse(Uint8List bytes, SubtitleFormat? hint) async {
  try {
    return await Isolate.run(() => SubtitleCodec.parse(bytes, hint: hint), debugName: 'subtitle-parse');
  } on Object catch (e) {
    debugPrint('[SubtitleIo] Parse isolate failed (${e.runtimeType}); parsing inline');
    return SubtitleCodec.parse(bytes, hint: hint);
  }
}

/// A picked file is larger than [SubtitleIo.maxBytes].
final class SubtitleFileTooLarge implements Exception {
  /// Creates the error.
  const SubtitleFileTooLarge();
}

/// What the import and export flows need from the app.
final class SubtitleIoEnvironment {
  /// Creates an environment; [readPick] defaults to [readFromFs].
  SubtitleIoEnvironment({
    required this.picker,
    required this.files,
    required this.fs,
    required this.deleter,
    required this.workDir,
    this.parse = isolateSubtitleParse,
    SubtitlePickReader? readPick,
    String Function()? newToken,
  })  : _readPick = readPick,
        newToken = newToken ?? _defaultToken;

  /// The system pickers.
  final MediaPicker picker;

  /// Save to Files and Share.
  final FileHandoff files;

  /// File access (reads picks, writes the export file).
  final StoreFs fs;

  /// The only delete path (D-44).
  final OwnedFileDeleter deleter;

  /// `<cache>/dovo/editor/work`.
  final String workDir;

  /// The parser.
  final SubtitleParser parse;

  final SubtitlePickReader? _readPick;

  /// A unique token for the export folder.
  final String Function() newToken;

  /// Reads [picked].
  Future<Uint8List?> readPick(PickedMedia picked) => (_readPick ?? readFromFs)(picked);

  /// Reads a `file://` URI or absolute path through [fs]; null for other schemes or a missing file.
  Future<Uint8List?> readFromFs(PickedMedia picked) async {
    final path = ImportPolicy.pathOf(picked.uri);
    if (path == null) return null;
    final stat = await fs.stat(path);
    if (stat.type != StoreEntityType.file) return null;
    if (stat.size > SubtitleIo.maxBytes) throw const SubtitleFileTooLarge();
    return fs.readBytes(path);
  }

  static int _counter = 0;

  static String _defaultToken() => '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}${(_counter++).toRadixString(36)}';
}

/// The environment of the app (engine picker and handoff, local files under the runtime's roots).
final subtitleIoEnvironmentProvider = Provider<SubtitleIoEnvironment>((ref) {
  final runtime = ref.watch(editorRuntimeProvider);
  if (runtime == null) throw EditorNotConfiguredError('subtitleIoEnvironmentProvider');
  final engine = ref.watch(renderEngineProvider);
  const fs = LocalStoreFs();
  return SubtitleIoEnvironment(
    picker: engine.picker,
    files: engine.files,
    fs: fs,
    deleter: OwnedFileDeleter(runtime.roots, fs: fs),
    workDir: runtime.roots.workDir,
  );
}, name: 'subtitleIoEnvironmentProvider');

// =================================================================================================
// Model
// =================================================================================================

/// The pure parts of the flows (unit-tested).
abstract final class SubtitleIo {
  /// The largest file the import reads (subtitle files are rarely above a few MB).
  static const int maxBytes = 20 * 1024 * 1024;

  /// The longest track name taken from a file name.
  static const int maxTrackName = 40;

  /// Issues listed in the import sheet; the rest are counted.
  static const int maxListedIssues = 5;

  /// Prefix of the export folders under `work/`.
  static const String exportFolderPrefix = 'subtitles-';

  static final RegExp _language = RegExp(r'^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$');

  /// The format named by the extension of [name], or null.
  static SubtitleFormat? formatOf(String name) {
    final ext = p.extension(name.split('?').first).toLowerCase();
    return switch (ext) {
      '.srt' => SubtitleFormat.srt,
      '.vtt' => SubtitleFormat.vtt,
      _ => null,
    };
  }

  /// The track name and language a file name suggests: `movie.en.srt` -> (`movie`, `en`),
  /// `Talk.srt` -> (`Talk`, null). Long names are cut to [maxTrackName] characters.
  static (String name, String? language) trackNameOf(String fileName) {
    var stem = p.basename(fileName.trim());
    final ext = stem.lastIndexOf('.');
    if (ext >= 0) stem = stem.substring(0, ext);
    String? language;
    final dot = stem.lastIndexOf('.');
    if (dot > 0) {
      final tag = stem.substring(dot + 1);
      if (_language.hasMatch(tag)) {
        language = tag;
        stem = stem.substring(0, dot);
      }
    }
    var name = stem.trim();
    final chars = name.characters;
    if (chars.length > maxTrackName) name = chars.take(maxTrackName).toString().trim();
    return (name, language);
  }

  /// The parsed cues as drafts for `ImportSubtitles`: the codec's rich cues (D-54: plain text,
  /// style spans, word timings relative to the cue start), or the v1 cues of a result without them.
  /// With rich subtitles off (`DOVO_AUTO_CAPTIONS`) always the v1 cues (S5-W).
  static List<SubtitleCueDraft> draftsOf(SubtitleParseResult result) {
    if (result.richCues.isEmpty || !EditorFlags.autoCaptionsEnabled) {
      return [
        for (final c in result.cues)
          if (c.endUs >= c.startUs) SubtitleCueDraft(TimeRange(c.startUs, c.endUs), c.text),
      ];
    }
    return [
      for (final c in result.richCues)
        if (c.endUs >= c.startUs) SubtitleCueDraft(TimeRange(c.startUs, c.endUs), c.text, spans: c.spans, words: c.words),
    ];
  }

  /// The speaker name of each draft of [draftsOf] (null: none), in the same order, for the
  /// speaker table of the imported track.
  static List<String?> draftSpeakersOf(SubtitleParseResult result) => result.richCues.isEmpty || !EditorFlags.autoCaptionsEnabled
      ? [for (final c in result.cues) if (c.endUs >= c.startUs) null]
      : [for (final c in result.richCues) if (c.endUs >= c.startUs) c.speaker];

  /// The cues of [track] for `SubtitleCodec.serialize`.
  static List<SubtitleCueData> cuesOf(Track track) => [
        for (final i in track.items)
          if (i is SubtitleCue) SubtitleCueData(i.start, i.end, i.text),
      ];

  /// The cues of [track] for `SubtitleCodec.serializeRich`: plain text, spans, word timings and
  /// the speaker's name from the track's speaker table. A cue without spans or words is read as v1
  /// (its balanced `<i>`/`<b>` markup becomes spans), so v1 text exports as before.
  static List<RichSubtitleCue> richCuesOf(Track track) {
    final data = track.subtitle;
    return [
      for (final i in track.items)
        if (i is SubtitleCue) _richCueOf(i, i.speaker == null ? null : data?.speakerById(i.speaker!)?.name),
    ];
  }

  static RichSubtitleCue _richCueOf(SubtitleCue cue, String? speaker) {
    if (cue.spans.isEmpty && cue.words.isEmpty) {
      return RichSubtitleCue.fromV1(SubtitleCueData(cue.start, cue.end, cue.text)).copyWith(speaker: speaker);
    }
    return RichSubtitleCue(cue.start, cue.end, cue.text, spans: cue.spans, words: cue.words, speaker: speaker);
  }

  /// [options] with the automatic fields decided for [track] (D-54): speaker names on when the
  /// track shows the name prefix and has speakers, RTL marks on for a right-to-left track.
  static SubtitleFileOptions optionsFor(Track track, SubtitleFileOptions options) {
    if (options.isResolved) return options;
    final data = track.subtitle ?? const SubtitleTrackData();
    final cues = [for (final i in track.items) if (i is SubtitleCue) i];
    return options.resolvedForTrack(
      direction: data.direction.hint,
      showsPrefix: data.speakerDisplay.showsPrefix,
      hasSpeakers: cues.any((c) => c.speaker != null && data.speakerById(c.speaker!) != null),
      cueTexts: [for (final c in cues) c.text],
    );
  }

  /// The BCP-47 tag of [track] (its language, else a translation's target, else the generator's,
  /// else `und`).
  static String languageOf(Track track) {
    final data = track.subtitle;
    final tag = data?.language ?? data?.provenance?.translation?.targetLanguage ?? data?.provenance?.language;
    return tag == null || tag.trim().isEmpty ? 'und' : tag.trim();
  }

  /// Whether [track] was made by translating another track (D-57).
  static bool isTranslated(Track track) =>
      track.subtitle?.provenance?.translation != null || track.items.any((i) => i is SubtitleCue && i.origin == CueOrigin.translated);

  /// The name of [track] in the export sheets: "Spanish (translated)" for a translated track
  /// (U18), else its lane name.
  static String exportLabelOf(EditProject project, Track track) => translatedLabelOf(track) ?? SubtitlesPanelModel.nameOf(project, track);

  /// "Spanish (translated)" for a translated [track] (U18); null for any other track.
  static String? translatedLabelOf(Track track) {
    if (!isTranslated(track)) return null;
    final tag = languageOf(track);
    return SubtitleFileStrings.translated(tag == 'und' ? SubtitleFileStrings.unknownLanguage : CaptionsStrings.languageName(tag));
  }

  /// The SRT/VTT bytes of [track] per [options] (D-54; automatic fields resolved for the track by
  /// [optionsFor]). [SubtitleFileOptions.v1] writes v1's bytes. With rich subtitles off
  /// (`DOVO_AUTO_CAPTIONS`, S5-W) every file is 1.1's `SubtitleCodec.serialize` of [cuesOf],
  /// whatever [options] say.
  static Uint8List fileBytesOf(Track track, SubtitleFormat format, [SubtitleFileOptions options = const SubtitleFileOptions()]) =>
      EditorFlags.autoCaptionsEnabled
          ? SubtitleCodec.serializeRich(richCuesOf(track), format, options: optionsFor(track, options))
          : SubtitleCodec.serialize(cuesOf(track), format);

  /// `<project>.<bcp47>.srt|vtt` for [track] of [project].
  static String exportFileName(EditProject project, Track track, SubtitleFormat format) =>
      SubtitleCodec.suggestedFileName(project.name, languageOf(track), format);

  /// The subtitle tracks of [project] that have captions, topmost first.
  static List<Track> exportableTracks(EditProject project) =>
      [for (final t in SubtitlesPanelModel.subtitleTracks(project)) if (t.items.any((i) => i is SubtitleCue)) t];

  /// Whether [track]'s captions came from Auto captions (a translated track is not generated).
  static bool isGenerated(Track track) =>
      !isTranslated(track) &&
      (track.subtitle?.provenance != null || track.items.any((i) => i is SubtitleCue && i.origin == CueOrigin.generated));

  /// The track a replace defaults to: [preferred] when it is an unlocked subtitle track, else the
  /// topmost unlocked one; null when there is none.
  static TrackId? replaceTargetIn(EditProject project, TrackId? preferred) {
    final tracks = SubtitlesPanelModel.subtitleTracks(project);
    for (final t in tracks) {
      if (t.id == preferred && !t.locked) return t.id;
    }
    for (final t in tracks) {
      if (!t.locked) return t.id;
    }
    return null;
  }

  /// The history label of an import (the speaker step joins the import's entry).
  static const String importLabel = 'Import subtitles';

  static int _importCounter = 0;

  /// A coalesce key unique to one import: the import and its speaker step
  /// ([speakerCommandFor]) are applied with it, so they make one history entry.
  static String importCoalesceKey() => 'subtitle-import:${DateTime.now().microsecondsSinceEpoch}:${_importCounter++}';

  /// The speaker step of an import (D-54, D-59): the file's speaker names ([SubtitleImportPreview.speakers])
  /// go into the speaker table of each lane that received [imported] cues (a name already in the
  /// table keeps its speaker; at most [maxSpeakersPerTrack]), and each imported cue is assigned its
  /// speaker. An SRT file showed the names as a `NAME: ` prefix, so a lane that does not show the
  /// prefix starts showing it (the captions read as in the file and export with the names again);
  /// a VTT voice was never shown, so the display stays. Null when the file names no speaker.
  ///
  /// [imported] is the import's selection (every cue it created). A cue is matched to its draft by
  /// frame range and cleaned text, as `ImportSubtitles` put it on the grid.
  static EditCommand? speakerCommandFor(SubtitleImportPreview preview, EditProject project, Set<ItemId> imported) {
    final names = preview.speakers;
    if (imported.isEmpty || !names.any((n) => n != null && n.trim().isNotEmpty)) return null;
    final rate = project.settings.frameRate;
    String keyOf(int k0, int k1, String text) => '$k0:$k1:$text';
    final pending = <String, List<String?>>{};
    for (var i = 0; i < preview.drafts.length && i < names.length; i++) {
      final draft = preview.drafts[i];
      final text = _cleanCueText(draft.text);
      if (text.trim().isEmpty) continue;
      var k0 = rate.frameIndexNearest(draft.range.start);
      if (k0 < 0) k0 = 0;
      var k1 = rate.frameIndexNearest(draft.range.end);
      if (k1 <= k0) k1 = k0 + 1;
      final name = names[i]?.trim();
      (pending[keyOf(k0, k1, text)] ??= <String?>[]).add(name == null || name.isEmpty ? null : name);
    }
    final commands = <EditCommand>[];
    for (final track in project.tracks) {
      if (track.kind != TrackKind.subtitle) continue;
      final byName = <String, Set<ItemId>>{};
      for (final item in track.items) {
        if (item is! SubtitleCue || !imported.contains(item.id)) continue;
        final queue = pending[keyOf(rate.frameIndexNearest(item.start), rate.frameIndexNearest(item.end), item.text)];
        if (queue == null || queue.isEmpty) continue;
        final name = queue.removeAt(0);
        if (name != null) (byName[name] ??= <ItemId>{}).add(item.id);
      }
      if (byName.isEmpty) continue;
      final data = track.subtitle ?? const SubtitleTrackData();
      final table = [...data.speakers];
      final idOf = <String, SpeakerId>{};
      for (final s in table) {
        idOf.putIfAbsent(s.name.trim(), () => s.id);
      }
      final used = {for (final s in table) s.id};
      var added = false;
      var n = 1;
      for (final name in byName.keys) {
        if (idOf.containsKey(name) || table.length >= maxSpeakersPerTrack) continue;
        SpeakerId id;
        do {
          id = SpeakerId('${speakerIdPrefix}import$n');
          n++;
        } while (used.contains(id));
        used.add(id);
        idOf[name] = id;
        table.add(Speaker(id: id, name: name, colorIndex: table.length));
        added = true;
      }
      if (added) commands.add(SetTrackSpeakers(track.id, table));
      if (preview.result.format == SubtitleFormat.srt && !data.speakerDisplay.showsPrefix) {
        commands.add(SetSpeakerDisplay(
            track.id, data.speakerDisplay == SpeakerDisplay.color ? SpeakerDisplay.prefixAndColor : SpeakerDisplay.prefix));
      }
      for (final e in byName.entries) {
        final id = idOf[e.key];
        if (id != null) commands.add(AssignSpeaker(e.value, id));
      }
    }
    return commands.isEmpty ? null : CompositeCommand(importLabel, commands);
  }

  /// Cue text as `ImportSubtitles` stores it: line endings normalized, every line trimmed, blank
  /// lines dropped.
  static String _cleanCueText(String s) => [
        for (final line in s.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n'))
          if (line.trim().isNotEmpty) line.trim(),
      ].join('\n');

  /// The command for [choice] on [preview].
  static ImportSubtitles commandFor(SubtitleImportPreview preview, SubtitleImportChoice choice) => switch (choice.mode) {
        SubtitleImportMode.newTrack => ImportSubtitles(preview.drafts, name: preview.trackName, language: preview.language),
        SubtitleImportMode.replace => ImportSubtitles(preview.drafts, mode: SubtitleImportMode.replace, track: choice.track),
      };
}

// =================================================================================================
// Import
// =================================================================================================

/// A parsed file, ready for the result sheet.
@immutable
final class SubtitleImportPreview {
  /// Creates a preview of [result] read from [fileName]; the new track's name and language come
  /// from the file name (`movie.en.srt` -> `movie`, `en`).
  factory SubtitleImportPreview({required String fileName, required SubtitleParseResult result}) {
    final (name, language) = SubtitleIo.trackNameOf(fileName);
    return SubtitleImportPreview._(
        fileName, result, SubtitleIo.draftsOf(result), List.unmodifiable(SubtitleIo.draftSpeakersOf(result)), name, language);
  }

  const SubtitleImportPreview._(this.fileName, this.result, this.drafts, this.speakers, this.trackName, this.language);

  /// The picked file's name.
  final String fileName;

  /// What the codec read.
  final SubtitleParseResult result;

  /// The cues to import.
  final List<SubtitleCueDraft> drafts;

  /// The speaker name of each of [drafts] (null: none), from the SRT `NAME: ` prefix or the VTT
  /// `<v Name>` voice; [SubtitleIo.speakerCommandFor] puts them on the imported track.
  final List<String?> speakers;

  /// What the D-54 mapping read from the file (styles, speakers, word timings).
  SubtitleImportMapping get mapping => SubtitleImportMapping.of(result);

  /// Name of a new track ('' lets the lane take its default name).
  final String trackName;

  /// Language of a new track, from the file name.
  final String? language;

  /// Whether anything can be imported.
  bool get canImport => drafts.isNotEmpty;
}

/// What the D-54 import mapping read from a file: the basic styles kept (and on how many cues),
/// the speakers (VTT `<v>` voices or the SRT `NAME: ` prefix) and the karaoke word timings (VTT
/// timestamp tags). The import sheet lists it (U18).
@immutable
final class SubtitleImportMapping {
  /// Creates a mapping.
  const SubtitleImportMapping({this.styledCues = 0, this.styles = const [], this.speakers = const [], this.timedCues = 0, this.words = 0});

  /// What [result]'s rich cues carry (only cues that import, as [SubtitleIo.draftsOf]).
  factory SubtitleImportMapping.of(SubtitleParseResult result) {
    final found = <SubtitleFileStyle>{};
    final speakers = <String>[];
    final seen = <String>{};
    var styled = 0, timed = 0, words = 0;
    for (final c in result.richCues) {
      if (c.endUs < c.startUs) continue;
      var any = false;
      for (final span in c.spans) {
        final st = span.style;
        void add(bool on, SubtitleFileStyle s) {
          if (!on) return;
          found.add(s);
          any = true;
        }

        add(st.bold == true, SubtitleFileStyle.bold);
        add(st.italic == true, SubtitleFileStyle.italic);
        add(st.underline == true, SubtitleFileStyle.underline);
        add(st.color != null, SubtitleFileStyle.colour);
        add(st.highlight.hasValue, SubtitleFileStyle.highlight);
      }
      if (any) styled++;
      if (c.words.isNotEmpty) {
        timed++;
        words += c.words.length;
      }
      final name = c.speaker?.trim();
      if (name != null && name.isNotEmpty && seen.add(name)) speakers.add(name);
    }
    return SubtitleImportMapping(
      styledCues: styled,
      styles: [for (final s in SubtitleFileStyle.values) if (found.contains(s)) s],
      speakers: List.unmodifiable(speakers),
      timedCues: timed,
      words: words,
    );
  }

  /// Cues with at least one mapped style.
  final int styledCues;

  /// The styles found, in [SubtitleFileStyle] order.
  final List<SubtitleFileStyle> styles;

  /// Speaker names in order of first appearance.
  final List<String> speakers;

  /// Cues with word timings.
  final int timedCues;

  /// Word timings in all.
  final int words;

  /// Whether nothing beyond plain text was mapped.
  bool get isEmpty => styledCues == 0 && speakers.isEmpty && timedCues == 0;

  /// The summary lines of the import sheet: styles, speakers, word timings (the ones present).
  List<String> get lines => [
        if (styledCues > 0) SubtitleFileStrings.stylesMapped(styledCues, styles),
        if (speakers.isNotEmpty) SubtitleFileStrings.speakersMapped(speakers),
        if (timedCues > 0) SubtitleFileStrings.wordTimingsMapped(timedCues, words),
      ];

  @override
  bool operator ==(Object other) =>
      other is SubtitleImportMapping &&
      other.styledCues == styledCues &&
      listEquals(other.styles, styles) &&
      listEquals(other.speakers, speakers) &&
      other.timedCues == timedCues &&
      other.words == words;

  @override
  int get hashCode => Object.hash(styledCues, Object.hashAll(styles), Object.hashAll(speakers), timedCues, words);

  // Privacy (rule 30): counts only, never the speaker names.
  @override
  String toString() => 'SubtitleImportMapping(styled: $styledCues, styles: ${styles.map((s) => s.name).join('/')}, '
      'speakers: ${speakers.length}, timed: $timedCues, words: $words)';
}

/// Outcome of [SubtitleImporter.pickAndLoad].
sealed class SubtitleLoadResult {
  const SubtitleLoadResult();
}

/// The picker was dismissed.
final class SubtitleLoadCancelled extends SubtitleLoadResult {
  /// Creates the result.
  const SubtitleLoadCancelled();
}

/// The file could not be read; [message] is ready to show.
final class SubtitleLoadFailed extends SubtitleLoadResult {
  /// Creates the result.
  const SubtitleLoadFailed(this.message);

  /// Copy for the user.
  final String message;
}

/// The file was parsed (possibly with nothing to import).
final class SubtitleLoaded extends SubtitleLoadResult {
  /// Creates the result.
  const SubtitleLoaded(this.preview);

  /// The preview.
  final SubtitleImportPreview preview;
}

/// Picks and parses one SRT/VTT file.
final class SubtitleImporter {
  /// Creates the importer over [env].
  const SubtitleImporter(this.env);

  /// The collaborators.
  final SubtitleIoEnvironment env;

  /// Shows the Files picker for subtitle files and reads the choice.
  Future<SubtitleLoadResult> pickAndLoad() async {
    final List<PickedMedia> picks;
    try {
      picks = await env.picker.pick(const MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.subtitle}, multiple: false));
    } on Object catch (e) {
      debugPrint('[SubtitleIo] Picker failed: ${e.runtimeType}');
      return const SubtitleLoadFailed(SubtitleIoStrings.pickerFailed);
    }
    if (picks.isEmpty) return const SubtitleLoadCancelled();
    return load(picks.first);
  }

  /// Reads and parses [picked].
  Future<SubtitleLoadResult> load(PickedMedia picked) async {
    final name = picked.displayName.trim().isEmpty ? p.basename(picked.uri) : picked.displayName.trim();
    try {
      final size = picked.sizeBytes;
      if (size != null && size > SubtitleIo.maxBytes) return SubtitleLoadFailed(SubtitleIoStrings.tooLarge(SubtitleIo.maxBytes ~/ (1024 * 1024)));
      final Uint8List? bytes;
      try {
        bytes = await env.readPick(picked);
      } on SubtitleFileTooLarge {
        return SubtitleLoadFailed(SubtitleIoStrings.tooLarge(SubtitleIo.maxBytes ~/ (1024 * 1024)));
      } on StoreFailure catch (e) {
        debugPrint('[SubtitleIo] Read failed: ${e.kind}');
        return const SubtitleLoadFailed(SubtitleIoStrings.cannotOpen);
      }
      if (bytes == null) return const SubtitleLoadFailed(SubtitleIoStrings.cannotOpen);
      final hint = SubtitleIo.formatOf(name) ?? SubtitleIo.formatOf(picked.uri);
      final result = await env.parse(bytes, hint);
      return SubtitleLoaded(SubtitleImportPreview(fileName: name, result: result));
    } on Object catch (e) {
      debugPrint('[SubtitleIo] Import read failed: ${e.runtimeType}');
      return const SubtitleLoadFailed(SubtitleIoStrings.readFailed);
    } finally {
      if (picked.isTemporaryCopy) await _deleteTemporary(picked);
    }
  }

  Future<void> _deleteTemporary(PickedMedia picked) async {
    final path = ImportPolicy.pathOf(picked.uri);
    if (path == null) return;
    try {
      await env.deleter.delete(path);
    } on Object catch (e) {
      debugPrint('[SubtitleIo] Could not delete a picked copy: ${e.runtimeType}');
    }
  }
}

/// Where the user chose to put the captions.
@immutable
final class SubtitleImportChoice {
  /// Creates a choice; [track] is required for [SubtitleImportMode.replace].
  const SubtitleImportChoice(this.mode, {this.track});

  /// New track or replace.
  final SubtitleImportMode mode;

  /// The track to replace.
  final TrackId? track;

  @override
  bool operator ==(Object other) => other is SubtitleImportChoice && other.mode == mode && other.track == track;

  @override
  int get hashCode => Object.hash(mode, track);

  @override
  String toString() => 'SubtitleImportChoice(${mode.name}, $track)';
}

/// Shows the import result sheet for [preview] over [project]; null when dismissed or when there
/// was nothing to import.
Future<SubtitleImportChoice?> showSubtitleImportSheet(
  BuildContext context, {
  required SubtitleImportPreview preview,
  required EditProject project,
  TrackId? replaceTarget,
}) =>
    showDovoSheet<SubtitleImportChoice>(
      context,
      title: SubtitleIoStrings.importTitle,
      isScrollControlled: false,
      builder: (context) => SubtitleImportSheet(
        preview: preview,
        project: project,
        replaceTarget: replaceTarget,
        onDone: (choice) => Navigator.of(context).pop(choice),
      ),
    );

/// The import result: what was read, what was skipped, and where the captions go.
class SubtitleImportSheet extends StatefulWidget {
  /// Creates the sheet content.
  const SubtitleImportSheet({super.key, required this.preview, required this.project, required this.onDone, this.replaceTarget});

  /// The parsed file.
  final SubtitleImportPreview preview;

  /// The project (its subtitle tracks).
  final EditProject project;

  /// The default track of Replace.
  final TrackId? replaceTarget;

  /// Called with the choice (null: cancelled).
  final ValueChanged<SubtitleImportChoice?> onDone;

  @override
  State<SubtitleImportSheet> createState() => _SubtitleImportSheetState();
}

class _SubtitleImportSheetState extends State<SubtitleImportSheet> {
  SubtitleImportMode _mode = SubtitleImportMode.newTrack;
  TrackId? _target;

  @override
  void initState() {
    super.initState();
    _target = SubtitleIo.replaceTargetIn(widget.project, widget.replaceTarget);
  }

  @override
  Widget build(BuildContext context) {
    final preview = widget.preview;
    final result = preview.result;
    final n = preview.drafts.length;
    final encoding = SubtitleIoStrings.encodingNote(result.detectedEncoding);
    final issues = result.issues;
    final tracks = SubtitlesPanelModel.subtitleTracks(widget.project);
    final canReplace = _target != null;
    // The choices scroll; the buttons stay pinned under them (DovoSheetBody).
    return DovoSheetBody(
      key: const ValueKey<String>('subtitleIo.import'),
      actions: [
        if (preview.canImport)
          DovoButtonBar(
            children: [
              DovoButton.secondary(label: SubtitleIoStrings.cancel, onPressed: () => widget.onDone(null)),
              DovoButton.primary(
                key: const ValueKey<String>('subtitleIo.importButton'),
                label: SubtitleIoStrings.importAction,
                icon: DovoIcons.import,
                onPressed: _mode == SubtitleImportMode.replace && _target == null ? null : _confirm,
              ),
            ],
          )
        else
          DovoButton.secondary(
            key: const ValueKey<String>('subtitleIo.closeButton'),
            label: SubtitleIoStrings.close,
            expand: true,
            onPressed: () => widget.onDone(null),
          ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            preview.canImport ? SubtitleIoStrings.found(n, preview.fileName) : SubtitleIoStrings.nothingFound(preview.fileName),
            key: const ValueKey<String>('subtitleIo.headline'),
            style: _style(DovoTextStyles.headline),
          ),
          const SizedBox(height: DovoSpacing.xxs),
          Text(
            result.format == SubtitleFormat.vtt ? SubtitleIoStrings.formatVtt : SubtitleIoStrings.formatSrt,
            style: _style(DovoTextStyles.caption, DovoColors.textSecondary),
          ),
          const SizedBox(height: DovoSpacing.sm),
          if (!preview.canImport) _Note(SubtitleIoStrings.nothingNextStep, icon: DovoIcons.info),
          if (encoding != null)
            _Note(
              encoding,
              key: const ValueKey<String>('subtitleIo.encoding'),
              icon: SubtitleIoStrings.isFallback(result.detectedEncoding) ? DovoIcons.warning : DovoIcons.info,
              color: SubtitleIoStrings.isFallback(result.detectedEncoding) ? DovoColors.warning : DovoColors.textSecondary,
            ),
          if (result.strippedTags > 0)
            _Note(SubtitleIoStrings.strippedTags(result.strippedTags), key: const ValueKey<String>('subtitleIo.stripped'), icon: DovoIcons.formatClear),
          if (result.ignoredSettings > 0)
            _Note(SubtitleIoStrings.ignoredSettings(result.ignoredSettings), key: const ValueKey<String>('subtitleIo.ignored'), icon: DovoIcons.info),
          ..._mappingNotes(preview.mapping),
          if (issues.isNotEmpty) _Issues(issues),
          if (preview.canImport) ...[
            DovoSectionHeader(SubtitleIoStrings.destination, padding: const EdgeInsets.fromLTRB(0, DovoSpacing.md, 0, DovoSpacing.sm)),
            DovoSegmentedControl<SubtitleImportMode>(
              key: const ValueKey<String>('subtitleIo.mode'),
              value: _mode,
              options: [
                const DovoOption(value: SubtitleImportMode.newTrack, label: SubtitleIoStrings.newTrack, icon: DovoIcons.add),
                DovoOption(value: SubtitleImportMode.replace, label: SubtitleIoStrings.replaceTrack, icon: DovoIcons.fileReplace, enabled: canReplace),
              ],
              onChanged: (m) => setState(() => _mode = m),
            ),
            const SizedBox(height: DovoSpacing.sm),
            if (_mode == SubtitleImportMode.newTrack)
              _Note(
                SubtitleIoStrings.newTrackNote(
                  preview.trackName.isEmpty ? SubtitleStrings.laneName(tracks.length + 1) : preview.trackName,
                  preview.language,
                ),
                icon: DovoIcons.subtitles,
                color: DovoColors.textSecondary,
              )
            else ...[
              for (final t in tracks)
                DovoListTile(
                  key: ValueKey<String>('subtitleIo.track.${t.id.value}'),
                  title: SubtitlesPanelModel.nameOf(widget.project, t),
                  subtitle: t.locked ? '${SubtitleIoStrings.cueCount(t.items.length)} · ${SubtitleIoStrings.locked}' : SubtitleIoStrings.cueCount(t.items.length),
                  leading: DovoIcon(t.locked ? DovoIcons.lock : DovoIcons.subtitles, size: 20, color: DovoColors.textSecondary),
                  trailing: t.id == _target ? const DovoIcon(DovoIcons.check, size: 20, color: DovoColors.primaryLight) : null,
                  selected: t.id == _target,
                  enabled: !t.locked,
                  dense: true,
                  onTap: () => setState(() => _target = t.id),
                ),
              if (_targetTrack(tracks) case final Track t)
                Padding(
                  padding: const EdgeInsets.only(top: DovoSpacing.xs),
                  child: _Note(
                    SubtitleIoStrings.replaceNote(t.items.length, SubtitlesPanelModel.nameOf(widget.project, t)),
                    icon: DovoIcons.info,
                    color: DovoColors.textSecondary,
                  ),
                ),
            ],
            if (!canReplace) _Note(SubtitleIoStrings.noReplaceTarget, icon: DovoIcons.info, color: DovoColors.textMuted),
          ],
        ],
      ),
    );
  }

  List<Widget> _mappingNotes(SubtitleImportMapping m) => !EditorFlags.autoCaptionsEnabled // EXTENDED: S5-W
      ? const <Widget>[]
      : [
        if (m.styledCues > 0)
          _Note(SubtitleFileStrings.stylesMapped(m.styledCues, m.styles),
              key: const ValueKey<String>('subtitleIo.mapped.styles'), icon: DovoIcons.captionStyle, color: DovoColors.textSecondary),
        if (m.speakers.isNotEmpty)
          _Note(SubtitleFileStrings.speakersMapped(m.speakers),
              key: const ValueKey<String>('subtitleIo.mapped.speakers'), icon: DovoIcons.speakers, color: DovoColors.textSecondary),
        if (m.timedCues > 0)
          _Note(SubtitleFileStrings.wordTimingsMapped(m.timedCues, m.words),
              key: const ValueKey<String>('subtitleIo.mapped.words'), icon: DovoIcons.karaoke, color: DovoColors.textSecondary),
      ];

  Track? _targetTrack(List<Track> tracks) {
    for (final t in tracks) {
      if (t.id == _target) return t;
    }
    return null;
  }

  void _confirm() {
    widget.onDone(_mode == SubtitleImportMode.newTrack
        ? const SubtitleImportChoice(SubtitleImportMode.newTrack)
        : SubtitleImportChoice(SubtitleImportMode.replace, track: _target));
  }
}

class _Issues extends StatelessWidget {
  const _Issues(this.issues);

  final List<SubtitleIssue> issues;

  @override
  Widget build(BuildContext context) {
    final listed = issues.take(SubtitleIo.maxListedIssues).toList();
    final more = issues.length - listed.length;
    return Padding(
      key: const ValueKey<String>('subtitleIo.issues'),
      padding: const EdgeInsets.only(top: DovoSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Note(SubtitleIoStrings.problemsHeading(issues.length), icon: DovoIcons.warning),
          for (final i in listed)
            Padding(
              padding: const EdgeInsets.only(left: 26, bottom: DovoSpacing.xxs),
              child: Text(SubtitleIoStrings.issue(i.line, i.kind), style: _style(DovoTextStyles.caption, DovoColors.textSecondary)),
            ),
          if (more > 0)
            Padding(
              padding: const EdgeInsets.only(left: 26),
              child: Text(SubtitleIoStrings.moreProblems(more), style: _style(DovoTextStyles.caption, DovoColors.textMuted)),
            ),
        ],
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text, {super.key, required this.icon, this.color = DovoColors.warning});

  final String text;
  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: DovoSpacing.xs),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.only(top: 1), child: ExcludeSemantics(child: DovoIcon(icon, size: 18, color: color))),
            const SizedBox(width: DovoSpacing.sm),
            Expanded(child: Text(text, style: _style(DovoTextStyles.caption, color))),
          ],
        ),
      );
}

TextStyle _style(TextStyle base, [Color? color]) => base.copyWith(fontFamily: DovoFonts.family, color: color);

// =================================================================================================
// Export
// =================================================================================================

/// Where the exported file goes.
enum SubtitleHandoff {
  /// The system's save dialog (Files / SAF).
  files,

  /// The share sheet.
  share,
}

/// What the user chose in the export sheet.
@immutable
final class SubtitleExportChoice {
  /// Creates a choice; [options] default to D-54's (automatic fields resolved per track on export).
  const SubtitleExportChoice({required this.track, required this.format, required this.handoff, this.options = const SubtitleFileOptions()});

  /// The track.
  final TrackId track;

  /// SRT or VTT.
  final SubtitleFormat format;

  /// Files or share.
  final SubtitleHandoff handoff;

  /// The file options (D-54).
  final SubtitleFileOptions options;

  @override
  bool operator ==(Object other) =>
      other is SubtitleExportChoice && other.track == track && other.format == format && other.handoff == handoff && other.options == options;

  @override
  int get hashCode => Object.hash(track, format, handoff, options);
}

/// How an export ended.
enum SubtitleExportStatus {
  /// Saved or shared.
  done,

  /// The user closed the system sheet.
  cancelled,

  /// Saving was not allowed.
  denied,

  /// The file could not be written.
  writeFailed,

  /// The handoff failed.
  failed,
}

/// Result of [SubtitleExporter.export].
@immutable
final class SubtitleExportOutcome {
  /// Creates an outcome.
  const SubtitleExportOutcome(this.status, this.fileName);

  /// How it ended.
  final SubtitleExportStatus status;

  /// The suggested file name.
  final String fileName;
}

/// Writes a track to a temporary SRT/VTT file, hands it over and deletes it.
final class SubtitleExporter {
  /// Creates the exporter over [env].
  const SubtitleExporter(this.env);

  /// The collaborators.
  final SubtitleIoEnvironment env;

  /// The bytes of [track] in [format] per [options] (D-54).
  static Uint8List bytesOf(Track track, SubtitleFormat format, [SubtitleFileOptions options = const SubtitleFileOptions()]) =>
      SubtitleIo.fileBytesOf(track, format, options);

  /// Exports [track] of [project] as [format] through [handoff], written per [options].
  Future<SubtitleExportOutcome> export(
    EditProject project,
    Track track,
    SubtitleFormat format,
    SubtitleHandoff handoff, {
    SubtitleFileOptions options = const SubtitleFileOptions(),
  }) async {
    final name = SubtitleIo.exportFileName(project, track, format);
    await _sweep();
    final dir = p.join(env.workDir, '${SubtitleIo.exportFolderPrefix}${env.newToken()}');
    final path = p.join(dir, name);
    try {
      try {
        await env.fs.createDirectory(dir);
        await env.fs.writeBytesSynced(path, bytesOf(track, format, options));
      } on Object catch (e) {
        debugPrint('[SubtitleIo] Could not write the caption file: ${e.runtimeType}');
        return SubtitleExportOutcome(SubtitleExportStatus.writeFailed, name);
      }
      try {
        final r = switch (handoff) {
          SubtitleHandoff.files => await env.files.saveToFiles(path, name),
          SubtitleHandoff.share => await env.files.share(path),
        };
        final status = switch (r.outcome) {
          FileHandoffOutcome.done => SubtitleExportStatus.done,
          FileHandoffOutcome.cancelled => SubtitleExportStatus.cancelled,
          FileHandoffOutcome.denied => SubtitleExportStatus.denied,
          FileHandoffOutcome.failed => SubtitleExportStatus.failed,
        };
        return SubtitleExportOutcome(status, name);
      } on Object catch (e) {
        debugPrint('[SubtitleIo] Handoff failed: ${e.runtimeType}');
        return SubtitleExportOutcome(SubtitleExportStatus.failed, name);
      }
    } finally {
      await _delete(dir);
    }
  }

  /// Removes export folders an earlier run could not delete.
  Future<void> _sweep() async {
    try {
      if (!(await env.fs.stat(env.workDir)).exists) return;
      for (final e in await env.fs.list(env.workDir)) {
        if (e.type == StoreEntityType.directory && p.basename(e.path).startsWith(SubtitleIo.exportFolderPrefix)) await _delete(e.path);
      }
    } on Object catch (e) {
      debugPrint('[SubtitleIo] Could not list the work folder: ${e.runtimeType}');
    }
  }

  Future<void> _delete(String dir) async {
    try {
      await env.deleter.delete(dir, recursive: true);
    } on Object catch (e) {
      debugPrint('[SubtitleIo] Could not delete a temporary caption file: ${e.runtimeType}');
    }
  }
}

/// Shows the export sheet over [project]; null when dismissed. [initialTrack] is preselected
/// when it has captions.
Future<SubtitleExportChoice?> showSubtitleExportSheet(BuildContext context, {required EditProject project, TrackId? initialTrack}) =>
    showDovoSheet<SubtitleExportChoice>(
      context,
      title: SubtitleIoStrings.exportTitle,
      isScrollControlled: false,
      builder: (context) => SubtitleExportSheet(
        project: project,
        initialTrack: initialTrack,
        onDone: (choice) => Navigator.of(context).pop(choice),
      ),
    );

/// The export sheet: track (when there are several; a translated one as "Spanish (translated)"),
/// SRT or VTT, the file options (D-54), the file name, Save to Files and Share.
class SubtitleExportSheet extends StatefulWidget {
  /// Creates the sheet content.
  const SubtitleExportSheet({super.key, required this.project, required this.onDone, this.initialTrack});

  /// The project.
  final EditProject project;

  /// The preselected track.
  final TrackId? initialTrack;

  /// Called with the choice (null: cancelled).
  final ValueChanged<SubtitleExportChoice?> onDone;

  @override
  State<SubtitleExportSheet> createState() => _SubtitleExportSheetState();
}

class _SubtitleExportSheetState extends State<SubtitleExportSheet> {
  SubtitleFormat _format = SubtitleFormat.srt;
  TrackId? _track;
  SubtitleFileOptions _options = const SubtitleFileOptions();

  @override
  void initState() {
    super.initState();
    final tracks = SubtitleIo.exportableTracks(widget.project);
    _track = tracks.any((t) => t.id == widget.initialTrack) ? widget.initialTrack : (tracks.isEmpty ? null : tracks.first.id);
  }

  @override
  Widget build(BuildContext context) {
    final project = widget.project;
    final tracks = SubtitleIo.exportableTracks(project);
    Track? track;
    for (final t in tracks) {
      if (t.id == _track) track = t;
    }
    final name = track == null ? null : SubtitleIo.exportFileName(project, track, _format);
    final resolved = track == null ? null : SubtitleIo.optionsFor(track, _options);
    // The options scroll; Share and Save stay pinned under them (DovoSheetBody).
    return DovoSheetBody(
      key: const ValueKey<String>('subtitleIo.export'),
      actions: [
        DovoButtonBar(
          children: [
            DovoButton.secondary(
              key: const ValueKey<String>('subtitleIo.share'),
              label: SubtitleIoStrings.share,
              icon: DovoIcons.share,
              onPressed: track == null ? null : () => _done(SubtitleHandoff.share),
            ),
            DovoButton.primary(
              key: const ValueKey<String>('subtitleIo.saveToFiles'),
              label: SubtitleIoStrings.saveToFiles,
              icon: DovoIcons.export,
              onPressed: track == null ? null : () => _done(SubtitleHandoff.files),
            ),
          ],
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (tracks.length > 1) ...[
            DovoSectionHeader(SubtitleIoStrings.exportTrack, padding: const EdgeInsets.fromLTRB(0, 0, 0, DovoSpacing.sm)),
            for (final t in tracks)
              DovoListTile(
                key: ValueKey<String>('subtitleIo.exportTrack.${t.id.value}'),
                title: SubtitleIo.exportLabelOf(project, t),
                subtitle: SubtitleIo.isGenerated(t)
                    ? '${SubtitleIoStrings.cueCount(SubtitleIo.cuesOf(t).length)} · ${SubtitleIoStrings.generated}'
                    : SubtitleIoStrings.cueCount(SubtitleIo.cuesOf(t).length),
                leading: DovoIcon(
                  SubtitleIo.isTranslated(t) ? DovoIcons.translate : (SubtitleIo.isGenerated(t) ? DovoIcons.ai : DovoIcons.subtitles),
                  size: 20,
                  color: DovoColors.textSecondary,
                ),
                trailing: t.id == _track ? const DovoIcon(DovoIcons.check, size: 20, color: DovoColors.primaryLight) : null,
                selected: t.id == _track,
                dense: true,
                onTap: () => setState(() => _track = t.id),
              ),
          ],
          DovoSectionHeader(SubtitleIoStrings.exportFormat, padding: const EdgeInsets.fromLTRB(0, DovoSpacing.sm, 0, DovoSpacing.sm)),
          DovoSegmentedControl<SubtitleFormat>(
            key: const ValueKey<String>('subtitleIo.format'),
            value: _format,
            options: const [
              DovoOption(value: SubtitleFormat.srt, label: SubtitleIoStrings.srt),
              DovoOption(value: SubtitleFormat.vtt, label: SubtitleIoStrings.vtt),
            ],
            onChanged: (f) => setState(() => _format = f),
          ),
          const SizedBox(height: DovoSpacing.sm),
          Text(
            _format == SubtitleFormat.srt ? SubtitleIoStrings.srtHint : SubtitleIoStrings.vttHint,
            style: _style(DovoTextStyles.caption, DovoColors.textSecondary),
          ),
          if (resolved != null && EditorFlags.autoCaptionsEnabled) // EXTENDED: S5-W
            SubtitleFileOptionsView(
              options: _options,
              speakersOn: resolved.speakerNames ?? false,
              rtlOn: resolved.rtlMarks ?? false,
              srt: _format == SubtitleFormat.srt,
              vtt: _format == SubtitleFormat.vtt,
              onChanged: (o) => setState(() => _options = o),
            ),
          if (name != null) ...[
            DovoSectionHeader(SubtitleIoStrings.fileName, padding: const EdgeInsets.fromLTRB(0, DovoSpacing.md, 0, DovoSpacing.xs)),
            Text(name, key: const ValueKey<String>('subtitleIo.fileName'), style: _style(DovoTextStyles.body)),
          ],
        ],
      ),
    );
  }

  void _done(SubtitleHandoff handoff) {
    final track = _track;
    if (track == null) return;
    Track? t;
    for (final x in SubtitleIo.exportableTracks(widget.project)) {
      if (x.id == track) t = x;
    }
    final options = t == null ? _options : SubtitleIo.optionsFor(t, _options);
    widget.onDone(SubtitleExportChoice(track: track, format: _format, handoff: handoff, options: options));
  }
}

/// The SRT/VTT file options of D-54 as switch rows (U18): "Keep basic styling", "Speaker names",
/// "Karaoke timings (VTT)" and "RTL marks". Shared by the caption file export sheet and the video
/// export's side files. [options] may leave speaker names and RTL marks automatic (null); the rows
/// then show [speakersOn] / [rtlOn] with an "Automatic" hint, and a tap makes the value explicit.
class SubtitleFileOptionsView extends StatelessWidget {
  /// Creates the rows; [srt] and [vtt] say which formats are written (karaoke needs VTT).
  const SubtitleFileOptionsView({
    super.key,
    required this.options,
    required this.speakersOn,
    required this.rtlOn,
    required this.srt,
    required this.vtt,
    required this.onChanged,
    this.singleTrack = true,
    this.padding = const EdgeInsets.fromLTRB(0, DovoSpacing.md, 0, DovoSpacing.xs),
  });

  /// The options as chosen (automatic fields null).
  final SubtitleFileOptions options;

  /// What "Speaker names" does while automatic.
  final bool speakersOn;

  /// What "RTL marks" does while automatic.
  final bool rtlOn;

  /// SRT is written.
  final bool srt;

  /// VTT is written.
  final bool vtt;

  /// Whether the options apply to one track (the automatic hint names "this track").
  final bool singleTrack;

  /// Padding of the section header.
  final EdgeInsets padding;

  /// Called with the new options.
  final ValueChanged<SubtitleFileOptions> onChanged;

  String _hint(String base, bool automatic, bool on, String severalTracks) {
    if (!automatic) return base;
    final auto = singleTrack ? (on ? SubtitleFileStrings.automaticOn : SubtitleFileStrings.automaticOff) : severalTracks;
    return '$base $auto';
  }

  @override
  Widget build(BuildContext context) {
    final speakers = options.speakerNames ?? speakersOn;
    final rtl = options.rtlMarks ?? rtlOn;
    final speakerHint = srt && vtt
        ? SubtitleFileStrings.speakerNamesBothHint
        : (vtt ? SubtitleFileStrings.speakerNamesVttHint : SubtitleFileStrings.speakerNamesSrtHint);
    return Column(
      key: const ValueKey<String>('subtitleIo.options'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoSectionHeader(SubtitleFileStrings.optionsSection, padding: padding),
        DovoSwitchRow(
          key: const ValueKey<String>('subtitleIo.opt.styling'),
          title: SubtitleFileStrings.keepStyling,
          subtitle: SubtitleFileStrings.keepStylingHint,
          value: options.keepStyling,
          dense: true,
          onChanged: (v) => onChanged(options.copyWith(keepStyling: v)),
        ),
        DovoSwitchRow(
          key: const ValueKey<String>('subtitleIo.opt.speakers'),
          title: SubtitleFileStrings.speakerNames,
          subtitle: _hint(speakerHint, options.speakerNames == null, speakersOn, SubtitleFileStrings.automaticSpeakers),
          value: speakers,
          dense: true,
          onChanged: (v) => onChanged(options.copyWith(speakerNames: v)),
        ),
        DovoSwitchRow(
          key: const ValueKey<String>('subtitleIo.opt.karaoke'),
          title: SubtitleFileStrings.karaokeTimings,
          subtitle: vtt ? SubtitleFileStrings.karaokeTimingsHint : SubtitleFileStrings.karaokeTimingsSrtOnly,
          value: vtt && options.karaokeTimings,
          dense: true,
          onChanged: vtt ? (v) => onChanged(options.copyWith(karaokeTimings: v)) : null,
        ),
        DovoSwitchRow(
          key: const ValueKey<String>('subtitleIo.opt.rtl'),
          title: SubtitleFileStrings.rtlMarks,
          subtitle: _hint(SubtitleFileStrings.rtlMarksHint, options.rtlMarks == null, rtlOn, SubtitleFileStrings.automaticRtl),
          value: rtl,
          dense: true,
          onChanged: (v) => onChanged(options.copyWith(rtlMarks: v)),
        ),
      ],
    );
  }
}

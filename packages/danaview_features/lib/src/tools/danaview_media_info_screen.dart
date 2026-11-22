import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_data/danaview_data.dart';
import 'package:danaview_domain/danaview_domain.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../controllers/providers.dart';
import '../library/files/library_store_providers.dart';
import '../library/library_format.dart';
import '../library/library_widgets.dart';
import 'media_info_library_picker.dart';
import 'media_info_reader.dart';
import 'media_tool_format.dart';
import 'media_tool_providers.dart';
import 'media_tool_widgets.dart';

export 'media_info_reader.dart'
    show MediaInfoReader, MediaInfoResult, MediaInfoMedia, MediaInfoPhoto, MediaInfoDocument, MediaInfoKind, mediaInfoKindOf;
export 'media_tool_format.dart' show cameraName;
export 'media_tool_providers.dart'
    show
        mediaInfoPickerProvider,
        mediaInspectorProvider,
        mediaInfoReaderProvider,
        mediaInfoFileTypes,
        MediaInfoPicker,
        PlatformMediaInfoPicker;

/// Opens Media info above everything with the file at [path] already inspected (the photo and
/// document viewers' "More details").
Future<void> openMediaInfo(BuildContext context, String path) {
  final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
  return Navigator.of(context, rootNavigator: true).push<void>(PageRouteBuilder<void>(
    settings: const RouteSettings(name: 'media-info'),
    transitionDuration: disable ? Duration.zero : DanaviewMotion.normal,
    reverseTransitionDuration: disable ? Duration.zero : DanaviewMotion.fast,
    pageBuilder: (routeContext, _, __) => DanaviewMediaInfoScreen(
      initialPath: path,
      onBack: () => Navigator.of(routeContext).maybePop(),
    ),
    transitionsBuilder: (context, animation, _, child) => FadeTransition(opacity: animation, child: child),
  ));
}

/// Media info: pick a video, audio file, photo or document (or use the video in the player) to see
/// its details, laid out for its kind, with a summary to copy. A photo's or video's location is
/// shown on the device and left out of the copied summary unless "Include location" is on.
class DanaviewMediaInfoScreen extends ConsumerStatefulWidget {
  const DanaviewMediaInfoScreen({super.key, required this.onBack, this.initialPath});

  final VoidCallback onBack;

  /// A file to inspect as soon as the screen opens.
  final String? initialPath;

  @override
  ConsumerState<DanaviewMediaInfoScreen> createState() => _DanaviewMediaInfoScreenState();
}

class _DanaviewMediaInfoScreenState extends ConsumerState<DanaviewMediaInfoScreen> {
  MediaInfoResult? _result;
  String? _error;
  String? _errorPath;

  /// The file being read, while it is.
  String? _loadingName;
  bool _picking = false;

  /// Copy details includes the location only when this is on; it starts off for every file.
  bool _includeLocation = false;

  /// Bumped by every read so a slow, superseded one can't replace a newer result.
  int _token = 0;

  @override
  void initState() {
    super.initState();
    final path = widget.initialPath;
    if (path != null) WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_inspect(path)));
  }

  Future<void> _choose(Future<String?> Function() pick) async {
    if (_picking) return;
    _picking = true;
    try {
      final path = await pick();
      if (path != null && mounted) await _inspect(path);
    } catch (e) {
      debugPrint('[MediaInfo] picker failed: ${e.runtimeType}');
      if (mounted) {
        DanaviewToast.show(
          context,
          "Couldn't open the picker. Please try again.",
          kind: DanaviewToastKind.error,
          icon: DanaviewIcons.error,
        );
      }
    } finally {
      _picking = false;
    }
  }

  Future<void> _inspect(String path) async {
    final token = ++_token;
    setState(() {
      _loadingName = fileNameOf(path);
      _error = null;
    });
    try {
      final result = await ref.read(mediaInfoReaderProvider).read(path);
      if (!mounted || token != _token) return;
      setState(() {
        _result = result;
        _includeLocation = false;
        _loadingName = null;
      });
    } catch (e) {
      if (!mounted || token != _token) return;
      if (e is! MediaInspectorException) debugPrint('[MediaInfo] read failed: ${e.runtimeType}');
      setState(() {
        _result = null;
        _loadingName = null;
        _errorPath = path;
        _error = e is MediaInspectorException ? e.message : 'Something went wrong while reading this file.';
      });
    }
  }

  String _summary(MediaInfoResult result) => switch (result) {
        MediaInfoMedia(:final info) => mediaInfoSummary(info, includeLocation: _includeLocation),
        MediaInfoPhoto(:final info) => photoInfoSummary(info, includeLocation: _includeLocation),
        MediaInfoDocument(:final info) => documentInfoSummary(info),
      };

  Future<void> _copy(MediaInfoResult result) async {
    try {
      await Clipboard.setData(ClipboardData(text: _summary(result)));
      if (mounted) {
        DanaviewToast.show(context, 'Details copied', kind: DanaviewToastKind.success, icon: DanaviewIcons.checkCircle);
      }
    } catch (e) {
      debugPrint('[MediaInfo] copy failed: ${e.runtimeType}');
      if (mounted) {
        DanaviewToast.show(
          context,
          "Couldn't copy the details.",
          kind: DanaviewToastKind.error,
          icon: DanaviewIcons.error,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = ref.watch(playerControllerProvider.select((s) => s.currentMediaRef));
    final result = _result;
    final loadingName = _loadingName;
    final error = _error;
    return MediaToolPage(
      title: 'Media info',
      subtitle: 'Details of any video, audio, photo or document',
      onBack: widget.onBack,
      children: [
        _sources(current != null && !current.isRemote ? current : null, busy: loadingName != null),
        if (loadingName != null)
          _LoadingCard(fileName: loadingName)
        else if (error != null)
          Padding(
            padding: const EdgeInsets.only(top: DanaviewSpacing.xl),
            child: DanaviewInlineEmpty(
              icon: DanaviewIcons.error,
              iconColor: DanaviewColors.errorLight,
              title: "Couldn't read this file",
              message: error,
              action: DanaviewButton.secondary(
                label: 'Try again',
                icon: DanaviewIcons.refresh,
                size: DanaviewButtonSize.sm,
                onPressed: () => _inspect(_errorPath!),
              ),
            ),
          )
        else if (result != null)
          ..._details(result)
        else
          const MediaToolFootnote(
            'Works with videos, audio, photos and documents. Danaview reads the file on this device to '
            'show its format and details, like codecs and tracks, camera settings or page counts. '
            'Nothing is changed or uploaded.',
          ),
      ],
    );
  }

  Widget _sources(MediaRef? current, {required bool busy}) {
    const chevron = Padding(
      padding: EdgeInsets.all(DanaviewSpacing.sm),
      child: DanaviewIcon(DanaviewIcons.chevronRight, size: 22, color: DanaviewColors.textMuted),
    );
    final picker = ref.watch(mediaInfoPickerProvider);
    final store = ref.watch(libraryStoreProvider);
    return DanaviewLibraryGroup(
      children: [
        if (picker.canPickPhotos)
          DanaviewLibraryRow(
            key: const ValueKey('media-info-from-photos'),
            leading: const DanaviewIconTile(DanaviewIcons.photos, size: 40),
            title: 'From Photos',
            subtitle: 'Photos and videos in your library',
            onTap: busy ? null : () => _choose(picker.pickFromPhotos),
            trailing: chevron,
          ),
        DanaviewLibraryRow(
          key: const ValueKey('media-info-from-files'),
          leading: const DanaviewIconTile(DanaviewIcons.folder, size: 40),
          title: 'From Files',
          subtitle: 'Videos, audio, photos and documents',
          onTap: busy ? null : () => _choose(picker.pickFromFiles),
          trailing: chevron,
        ),
        if (store != null)
          DanaviewLibraryRow(
            key: const ValueKey('media-info-from-library'),
            leading: const DanaviewIconTile(DanaviewIcons.library, size: 40),
            title: 'From Danaview library',
            subtitle: 'Files you imported into Danaview',
            onTap: busy ? null : () => _choose(() => showMediaInfoLibraryPicker(context, MediaInfoLibraryFile.of(store))),
            trailing: chevron,
          ),
        if (current != null)
          DanaviewLibraryRow(
            leading: const DanaviewIconTile(DanaviewIcons.video, size: 40),
            title: current.title,
            titleMaxLines: 2,
            subtitle: 'Now in the player',
            onTap: busy ? null : () => _inspect(current.pathOrUri),
            semanticLabel: 'Inspect the video in the player: ${current.title}',
            trailing: chevron,
          ),
      ],
    );
  }

  List<Widget> _details(MediaInfoResult result) {
    final (icon, title, facts, badges, warnings) = switch (result) {
      MediaInfoMedia(:final info) => (
          _mediaIcon(info),
          info.title ?? info.fileName,
          [
            if (info.container.shortName.isNotEmpty) info.container.shortName,
            formatDataSize(info.sizeBytes),
            if (info.duration != null) formatClock(info.duration!),
          ],
          _mediaBadges(info),
          info.warnings,
        ),
      MediaInfoPhoto(:final info) => (
          DanaviewIcons.photo,
          info.fileName,
          [
            info.format,
            if (info.megapixels != null) formatMegapixels(info.megapixels!),
            formatDataSize(info.sizeBytes),
          ],
          _photoBadges(info),
          info.warnings,
        ),
      MediaInfoDocument(:final info) => (
          _documentIcon(info.type),
          info.title ?? info.fileName,
          [
            info.typeLabel,
            formatDataSize(info.sizeBytes),
            if (info.pageCount != null) formatCount(info.pageCount!, 'page'),
            if (info.slideCount != null) formatCount(info.slideCount!, 'slide'),
          ],
          _documentBadges(info),
          [
            if (info.locked == true) "This PDF is locked with a password, so its pages and details can't be read.",
            ...info.warnings,
          ],
        ),
    };
    return [
      const SizedBox(height: DanaviewSpacing.xl),
      _SummaryCard(
        icon: icon,
        title: title,
        fileName: title == result.fileName ? null : result.fileName,
        facts: facts,
        badges: badges,
        onCopy: () => _copy(result),
      ),
      if (warnings.isNotEmpty) ...[
        const SizedBox(height: DanaviewSpacing.md),
        _NotesCard(notes: warnings),
      ],
      ...switch (result) {
        MediaInfoMedia(:final info) => _mediaSections(info),
        MediaInfoPhoto(:final info) => _photoSections(info),
        MediaInfoDocument(:final info) => _documentSections(info),
      },
    ];
  }

  // File

  List<Widget> _fileSection({required String path, required String fileName, required int size, DateTime? modified, List<Widget> extra = const []}) {
    final folder = path.length > fileName.length ? path.substring(0, path.length - fileName.length - 1) : null;
    return [
      const DanaviewLibrarySectionHeader('File'),
      MediaInfoGroup(
        rows: [
          MediaInfoRow('Name', fileName, valueMaxLines: 6),
          MediaInfoRow('Size', '${formatDataSize(size)} (${formatThousands(size)} bytes)'),
          if (modified != null) MediaInfoRow('Modified', formatDateTime(modified)),
          ...extra,
          // Picked files on phones are temporary copies whose folder means nothing to people.
          if (folder != null && folder.isNotEmpty && !context.isTouchPlatform) MediaInfoRow('Folder', folder),
        ],
      ),
    ];
  }

  // Location (photos and videos)

  List<Widget> _locationSection(MediaLocation location) => [
        const DanaviewLibrarySectionHeader('Location'),
        MediaInfoGroup(
          rows: [
            const MediaInfoRow('Contains location', 'Yes', valueColor: DanaviewColors.warning),
            MediaInfoRow('Coordinates', formatCoordinates(location)),
            if (location.altitude != null) MediaInfoRow('Altitude', formatAltitude(location.altitude!)),
          ],
        ),
        const SizedBox(height: DanaviewSpacing.sm),
        DanaviewLibraryGroup(
          children: [
            DanaviewSwitchRow(
              key: const ValueKey('media-info-include-location'),
              leading: const DanaviewIconTile(DanaviewIcons.location),
              title: 'Include location',
              subtitle: 'Add it when you copy the details',
              value: _includeLocation,
              onChanged: (value) => setState(() => _includeLocation = value),
            ),
          ],
        ),
        const MediaToolFootnote('The location stays on this device. Copied details leave it out unless you turn this on.'),
      ];

  // Video and audio

  IconData _mediaIcon(MediaFileInfo info) =>
      info.videoTracks.isEmpty && info.audioTracks.isNotEmpty ? DanaviewIcons.audio : DanaviewIcons.video;

  List<Widget> _mediaBadges(MediaFileInfo info) {
    final video = info.videoTracks.firstOrNull;
    final audioChannels = info.audioTracks.map((t) => t.channels ?? 0).fold(0, (a, b) => a > b ? a : b);
    final resolution =
        video?.width != null && video?.height != null ? resolutionName(video!.width!, video.height!) : null;
    final surround = surroundName(audioChannels);
    return [
      if (resolution != null) DanaviewBadge(resolution, color: DanaviewColors.textSecondary),
      if (video?.hdr != null) DanaviewBadge(video!.hdr!, color: DanaviewColors.textSecondary),
      if ((video?.bitDepth ?? 0) > 8) DanaviewBadge('${video!.bitDepth}-bit', color: DanaviewColors.textSecondary),
      if (surround != null) DanaviewBadge(surround, color: DanaviewColors.textSecondary),
      if (info.fastStart == true) const DanaviewBadge('Fast start', color: DanaviewColors.success),
      if (info.tracks.any((t) => t.encrypted)) const DanaviewBadge('Encrypted', color: DanaviewColors.errorLight),
    ];
  }

  List<Widget> _mediaSections(MediaFileInfo info) {
    final videos = info.videoTracks;
    final audios = info.audioTracks;
    final subtitles = info.subtitleTracks;
    String heading(String label, int index, int count) => count > 1 ? '$label ${index + 1}' : label;
    final streaming = formatFastStart(info);
    return [
      ..._fileSection(
        path: info.path,
        fileName: info.fileName,
        size: info.sizeBytes,
        modified: info.modified,
        extra: [if (info.createdAt != null) MediaInfoRow('Recorded', formatDateTime(info.createdAt!))],
      ),
      const DanaviewLibrarySectionHeader('Format'),
      MediaInfoGroup(
        rows: [
          MediaInfoRow('Container', formatContainer(info.container)),
          MediaInfoRow('Duration', info.duration == null ? 'Unknown' : formatClock(info.duration!)),
          if (info.overallBitrate != null) MediaInfoRow('Overall bitrate', formatBitRate(info.overallBitrate!)),
          if (streaming != null)
            MediaInfoRow(
              'Streaming',
              streaming,
              valueColor: info.fastStart == true ? DanaviewColors.success : DanaviewColors.warning,
            ),
          if (info.container.hasTrackDetails)
            MediaInfoRow(
              'Tracks',
              [
                formatCount(videos.length, 'video'),
                '${audios.length} audio',
                formatCount(subtitles.length, 'subtitle'),
              ].join(' · '),
            ),
          if (info.title != null) MediaInfoRow('Title', info.title!),
          if (info.encoder != null) MediaInfoRow('Written by', info.encoder!),
        ],
      ),
      for (var i = 0; i < videos.length; i++) ...[
        DanaviewLibrarySectionHeader(heading('Video', i, videos.length)),
        MediaInfoGroup(rows: _videoRows(videos[i])),
      ],
      for (var i = 0; i < audios.length; i++) ...[
        DanaviewLibrarySectionHeader(heading('Audio', i, audios.length)),
        MediaInfoGroup(rows: _audioRows(audios[i])),
      ],
      if (subtitles.isNotEmpty) ...[
        const DanaviewLibrarySectionHeader('Subtitles'),
        DanaviewLibraryGroup(children: [for (final track in subtitles) _subtitleRow(track)]),
      ],
      if (info.location != null) ..._locationSection(info.location!),
    ];
  }

  List<Widget> _videoRows(MediaTrackInfo t) => [
        MediaInfoRow('Codec', t.codec),
        if (t.profile != null) MediaInfoRow('Profile', t.profile!),
        if (t.width != null && t.height != null) MediaInfoRow('Resolution', formatResolution(t.width!, t.height!)),
        if (t.frameRate != null) MediaInfoRow('Frame rate', formatFrameRate(t.frameRate!)),
        if (t.bitDepth != null) MediaInfoRow('Bit depth', '${t.bitDepth}-bit'),
        if (t.hdr != null) MediaInfoRow('HDR', t.hdr!),
        if (t.rotation != 0) MediaInfoRow('Rotation', '${formatRotation(t.rotation)} clockwise'),
        if (t.bitrate != null) MediaInfoRow('Bitrate', formatBitRate(t.bitrate!)),
        ..._commonRows(t),
      ];

  List<Widget> _audioRows(MediaTrackInfo t) => [
        MediaInfoRow('Codec', t.codec),
        if (t.profile != null) MediaInfoRow('Profile', t.profile!),
        if (t.channels != null) MediaInfoRow('Channels', formatChannels(t.channels!)),
        if (t.sampleRate != null) MediaInfoRow('Sample rate', formatSampleRate(t.sampleRate!)),
        if (t.bitDepth != null) MediaInfoRow('Bit depth', '${t.bitDepth}-bit'),
        if (t.bitrate != null) MediaInfoRow('Bitrate', formatBitRate(t.bitrate!)),
        ..._commonRows(t),
      ];

  List<Widget> _commonRows(MediaTrackInfo t) => [
        if (t.language != null) MediaInfoRow('Language', formatLanguage(t.language!)),
        if (t.name != null) MediaInfoRow('Name', t.name!),
        if (t.encrypted) const MediaInfoRow('Protection', 'Encrypted (DRM)', valueColor: DanaviewColors.warning),
      ];

  Widget _subtitleRow(MediaTrackInfo t) {
    final details = [
      t.codec,
      if (t.name != null) t.name!,
      if (t.isForced) 'Forced',
      if (t.encrypted) 'Encrypted',
    ];
    return DanaviewLibraryRow(
      leading: const DanaviewIconTile(DanaviewIcons.subtitles, size: 40),
      title: t.language == null ? 'Unknown language' : formatLanguage(t.language!),
      titleMaxLines: 2,
      subtitle: details.join(' · '),
      subtitleMaxLines: 3,
      badge: t.isDefault ? 'Default' : null,
    );
  }

  // Photos

  List<Widget> _photoBadges(PhotoFileInfo info) => [
        if (info.hdr != null || info.gainMap != null) const DanaviewBadge('HDR', color: DanaviewColors.textSecondary),
        if (info.livePhoto == true) const DanaviewBadge('Live', color: DanaviewColors.textSecondary),
        if (info.format.contains('RAW') || info.format == 'DNG') const DanaviewBadge('RAW', color: DanaviewColors.textSecondary),
        if ((info.bitDepth ?? 0) > 8) DanaviewBadge('${info.bitDepth}-bit', color: DanaviewColors.textSecondary),
        if (info.depthMap) const DanaviewBadge('Depth', color: DanaviewColors.textSecondary),
        if (info.location != null) const DanaviewBadge('GPS', color: DanaviewColors.warning),
      ];

  List<Widget> _photoSections(PhotoFileInfo info) {
    final camera = cameraName(info.cameraMake, info.cameraModel);
    final cameraRows = [
      if (camera != null) MediaInfoRow('Model', camera),
      if (info.lens != null) MediaInfoRow('Lens', info.lens!, valueMaxLines: 3),
      if (info.focalLength != null || info.focalLength35 != null)
        MediaInfoRow('Focal length', formatFocalLength(info.focalLength, info.focalLength35)),
      if (info.aperture != null) MediaInfoRow('Aperture', formatAperture(info.aperture!)),
      if (info.exposureSeconds != null) MediaInfoRow('Shutter speed', formatShutter(info.exposureSeconds!)),
      if (info.iso != null) MediaInfoRow('ISO', '${info.iso}'),
      if (info.exposureBias != null) MediaInfoRow('Exposure', formatExposureBias(info.exposureBias!)),
      if (info.flash != null) MediaInfoRow('Flash', formatFlash(info.flash!)),
      if (info.whiteBalance != null) MediaInfoRow('White balance', formatWhiteBalance(info.whiteBalance!)),
    ];
    return [
      ..._fileSection(path: info.path, fileName: info.fileName, size: info.sizeBytes, modified: info.modified),
      const DanaviewLibrarySectionHeader('Image'),
      MediaInfoGroup(
        rows: [
          MediaInfoRow('Format', info.format),
          if (info.width != null && info.height != null)
            MediaInfoRow('Dimensions', formatPhotoDimensions(info.width!, info.height!)),
          if (info.frameCount > 1) MediaInfoRow('Images', formatThousands(info.frameCount)),
          if (info.colorProfile != null) MediaInfoRow('Colour profile', info.colorProfile!),
          if (info.colorModel != null) MediaInfoRow('Colour model', info.colorModel!),
          if (info.bitDepth != null) MediaInfoRow('Bit depth', '${info.bitDepth}-bit'),
          if (info.hasAlpha) const MediaInfoRow('Transparency', 'Yes'),
          if (info.hdr != null) MediaInfoRow('HDR', info.hdr!),
          if (info.gainMap != null) MediaInfoRow('HDR gain map', 'Yes (${info.gainMap})'),
          if (info.depthMap) const MediaInfoRow('Depth map', 'Yes (Portrait)'),
          if (info.livePhoto != null) MediaInfoRow('Live Photo', formatYesNo(info.livePhoto!)),
          if (info.takenAt != null) MediaInfoRow('Taken', formatTaken(info.takenAt!, info.takenOffset)),
          if (info.orientation != null && info.orientation != 1) MediaInfoRow('Orientation', formatOrientation(info.orientation!)),
          if (info.software != null) MediaInfoRow('Software', info.software!),
        ],
      ),
      if (cameraRows.isNotEmpty) ...[
        const DanaviewLibrarySectionHeader('Camera'),
        MediaInfoGroup(rows: cameraRows),
      ],
      if (info.location != null) ..._locationSection(info.location!),
    ];
  }

  // Documents

  IconData _documentIcon(DocumentFileType type) => switch (type) {
        DocumentFileType.pdf => DanaviewIcons.pdf,
        DocumentFileType.word => DanaviewIcons.word,
        DocumentFileType.spreadsheet => DanaviewIcons.excel,
        DocumentFileType.presentation => DanaviewIcons.powerpoint,
        DocumentFileType.text => DanaviewIcons.text,
        DocumentFileType.epub || DocumentFileType.other => DanaviewIcons.document,
      };

  List<Widget> _documentBadges(DocumentFileInfo info) => [
        if (info.locked == true)
          const DanaviewBadge('Locked', color: DanaviewColors.errorLight)
        else if (info.encrypted == true)
          const DanaviewBadge('Encrypted', color: DanaviewColors.errorLight),
        if (info.hasForms == true) const DanaviewBadge('Form', color: DanaviewColors.textSecondary),
        if (info.hasText == false) const DanaviewBadge('Scanned', color: DanaviewColors.textSecondary),
      ];

  List<Widget> _documentSections(DocumentFileInfo info) {
    final checked = info.pagesChecked;
    final security = [
      if (info.encrypted != null) MediaInfoRow('Encryption', info.encrypted! ? 'Encrypted' : 'None'),
      if (info.locked != null) MediaInfoRow('Password', info.locked! ? 'Needed to open' : 'Not needed to open'),
      if (info.allowsCopying != null)
        MediaInfoRow('Copying text', info.allowsCopying! ? 'Allowed' : 'Not allowed',
            valueColor: info.allowsCopying! ? null : DanaviewColors.warning),
      if (info.allowsPrinting != null)
        MediaInfoRow('Printing', info.allowsPrinting! ? 'Allowed' : 'Not allowed',
            valueColor: info.allowsPrinting! ? null : DanaviewColors.warning),
    ];
    return [
      ..._fileSection(path: info.path, fileName: info.fileName, size: info.sizeBytes, modified: info.modified),
      const DanaviewLibrarySectionHeader('Document'),
      MediaInfoGroup(
        rows: [
          MediaInfoRow('Type', info.typeLabel),
          if (info.pdfVersion != null) MediaInfoRow('PDF version', info.pdfVersion!),
          if (info.pageCount != null) MediaInfoRow('Pages', formatThousands(info.pageCount!)),
          if (info.pageWidth != null && info.pageHeight != null)
            MediaInfoRow('Page size', formatPageSize(info.pageWidth!, info.pageHeight!)),
          if (info.slideCount != null) MediaInfoRow('Slides', formatThousands(info.slideCount!)),
          if (info.sheetCount != null) MediaInfoRow('Sheets', formatThousands(info.sheetCount!)),
          if (info.wordCount != null) MediaInfoRow('Words', formatThousands(info.wordCount!)),
          if (info.lineCount != null) MediaInfoRow('Lines', formatThousands(info.lineCount!)),
          if (info.characterCount != null) MediaInfoRow('Characters', formatThousands(info.characterCount!)),
          if (info.title != null) MediaInfoRow('Title', info.title!, valueMaxLines: 6),
          if (info.author != null) MediaInfoRow('Author', info.author!),
          if (info.subject != null) MediaInfoRow('Subject', info.subject!, valueMaxLines: 6),
          if (info.keywords != null) MediaInfoRow('Keywords', info.keywords!, valueMaxLines: 6),
          if (info.language != null) MediaInfoRow('Language', formatLanguage(info.language!)),
          if (info.creator != null) MediaInfoRow('Created with', info.creator!),
          if (info.producer != null) MediaInfoRow('Producer', info.producer!),
          if (info.createdAt != null) MediaInfoRow('Created', formatDateTime(info.createdAt!)),
          if (info.modifiedAt != null) MediaInfoRow('Last saved', formatDateTime(info.modifiedAt!)),
          if (info.hasText != null) MediaInfoRow('Text layer', info.hasText! ? 'Yes' : 'No (probably scanned pages)'),
          if (info.hasOutline != null) MediaInfoRow('Outline', formatYesNo(info.hasOutline!)),
          if (info.hasForms != null) MediaInfoRow('Form fields', formatYesNo(info.hasForms!)),
          if (info.annotationCount != null)
            MediaInfoRow(
              'Annotations',
              checked == null ? formatThousands(info.annotationCount!) : '${formatThousands(info.annotationCount!)} in the first $checked pages',
            ),
        ],
      ),
      if (security.isNotEmpty) ...[
        const DanaviewLibrarySectionHeader('Security'),
        MediaInfoGroup(rows: security),
      ],
    ];
  }
}

class _LoadingCard extends StatelessWidget {
  const _LoadingCard({required this.fileName});

  final String fileName;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: DanaviewSpacing.xl),
      child: DanaviewSurface(
        color: DanaviewColors.surface,
        padding: const EdgeInsets.all(DanaviewSpacing.lg),
        child: Row(
          children: [
            const DanaviewSpinner(size: 24),
            const SizedBox(width: DanaviewSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Reading the file…', style: DanaviewTextStyles.headline),
                  const SizedBox(height: 2),
                  Text(fileName, maxLines: 2, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.caption),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The file at a glance: its name, key facts, badges and Copy.
class _SummaryCard extends StatelessWidget {
  const _SummaryCard({
    required this.icon,
    required this.title,
    required this.fileName,
    required this.facts,
    required this.badges,
    required this.onCopy,
  });

  final IconData icon;
  final String title;

  /// Shown under [title] when the title isn't the file name.
  final String? fileName;
  final List<String> facts;
  final List<Widget> badges;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return DanaviewSurface(
      shadow: DanaviewShadow.subtle,
      padding: const EdgeInsets.all(DanaviewSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DanaviewIconTile(icon, size: 44),
              const SizedBox(width: DanaviewSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: DanaviewTextStyles.headline.copyWith(fontSize: 16, height: 1.3),
                    ),
                    if (fileName != null) ...[
                      const SizedBox(height: 2),
                      Text(fileName!, maxLines: 2, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.caption),
                    ],
                    const SizedBox(height: 4),
                    Text(
                      facts.join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: DanaviewTextStyles.caption.copyWith(fontSize: 13),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (badges.isNotEmpty) ...[
            const SizedBox(height: DanaviewSpacing.md),
            Wrap(spacing: 6, runSpacing: 6, children: badges),
          ],
          const SizedBox(height: DanaviewSpacing.md),
          DanaviewButton.secondary(
            label: 'Copy details',
            icon: DanaviewIcons.copy,
            size: DanaviewButtonSize.sm,
            onPressed: onCopy,
          ),
        ],
      ),
    );
  }
}

class _NotesCard extends StatelessWidget {
  const _NotesCard({required this.notes});

  final List<String> notes;

  @override
  Widget build(BuildContext context) {
    return DanaviewSurface(
      color: DanaviewColors.surface,
      padding: const EdgeInsets.all(DanaviewSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < notes.length; i++) ...[
            if (i > 0) const SizedBox(height: DanaviewSpacing.sm),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: DanaviewIcon(DanaviewIcons.info, size: 18, color: DanaviewColors.warning),
                ),
                const SizedBox(width: 10),
                Expanded(child: Text(notes[i], style: DanaviewTextStyles.bodySecondary)),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

import '../../library/library_widgets.dart';
import 'media_tool_format.dart';

/// One library file Media info can open.
@immutable
class MediaInfoLibraryFile {
  const MediaInfoLibraryFile({required this.path, required this.name, required this.kind, required this.sizeBytes});

  /// The library file entries of [store], newest first (at most [limit]).
  static List<MediaInfoLibraryFile> of(LibraryStore store, {int limit = 500}) {
    final entries = store.reader.allEntries()..sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return [
      for (final e in entries.take(limit))
        MediaInfoLibraryFile(
          path: store.paths.entryFile(e.id, e.displayName),
          name: e.displayName,
          kind: e.kind,
          sizeBytes: e.sizeBytes,
        ),
    ];
  }

  final String path;
  final String name;
  final FileKind kind;
  final int sizeBytes;

  // Never prints the name or the path.
  @override
  String toString() => 'MediaInfoLibraryFile(${kind.name})';
}

IconData _iconOf(FileKind kind) => switch (kind) {
      FileKind.video => DovoIcons.video,
      FileKind.photo => DovoIcons.photo,
      FileKind.audio => DovoIcons.audio,
      FileKind.document => DovoIcons.document,
      _ => DovoIcons.file,
    };

String _kindLabel(FileKind kind) => switch (kind) {
      FileKind.video => 'Video',
      FileKind.photo => 'Photo',
      FileKind.audio => 'Audio',
      FileKind.document => 'Document',
      _ => 'File',
    };

/// A sheet of the library's files with a name search; resolves to the tapped file's path, or null
/// when dismissed.
Future<String?> showMediaInfoLibraryPicker(BuildContext context, List<MediaInfoLibraryFile> files) =>
    showDovoSheet<String>(
      context,
      title: 'Choose from Dovo',
      builder: (sheetContext) => _LibraryPickerBody(files: files, onPick: (path) => Navigator.of(sheetContext).pop(path)),
    );

class _LibraryPickerBody extends StatefulWidget {
  const _LibraryPickerBody({required this.files, required this.onPick});

  final List<MediaInfoLibraryFile> files;
  final ValueChanged<String> onPick;

  @override
  State<_LibraryPickerBody> createState() => _LibraryPickerBodyState();
}

class _LibraryPickerBodyState extends State<_LibraryPickerBody> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    if (widget.files.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: DovoSpacing.lg),
        child: DovoInlineEmpty(
          icon: DovoIcons.library,
          title: 'No files yet',
          message: 'Import videos, photos or documents into Dovo first.',
        ),
      );
    }
    final query = _query.trim().toLowerCase();
    final shown = query.isEmpty ? widget.files : widget.files.where((f) => f.name.toLowerCase().contains(query)).toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DovoSearchField(
          hint: 'Search the library',
          debounce: Duration.zero,
          onChanged: (value) => setState(() => _query = value),
        ),
        const SizedBox(height: DovoSpacing.sm),
        Flexible(
          child: shown.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: DovoSpacing.lg),
                  child: Text('No files match.', textAlign: TextAlign.center, style: DovoTextStyles.bodySecondary),
                )
              : ListView.builder(
                  shrinkWrap: true,
                  itemCount: shown.length,
                  itemBuilder: (context, i) {
                    final file = shown[i];
                    return DovoListTile(
                      leading: DovoIconTile(_iconOf(file.kind)),
                      title: file.name,
                      subtitle: '${_kindLabel(file.kind)} · ${formatDataSize(file.sizeBytes)}',
                      onTap: () => widget.onPick(file.path),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

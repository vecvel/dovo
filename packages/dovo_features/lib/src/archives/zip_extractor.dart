import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_library/dovo_library.dart';
import 'package:flutter/foundation.dart' show immutable;
import 'package:path/path.dart' as p;

import 'video_merge_port.dart';
import 'zip_inspector.dart';
import 'zip_stream_proxy.dart';

/// Progress snapshot emitted while extracting or merging a `.zip` archive.
@immutable
final class ZipExtractProgress {
  const ZipExtractProgress({
    required this.completedFiles,
    required this.totalFiles,
    required this.currentFileName,
    required this.bytesProcessed,
    required this.totalBytes,
  });

  final int completedFiles;
  final int totalFiles;
  final String currentFileName;
  final int bytesProcessed;
  final int totalBytes;

  double? get fraction =>
      totalBytes > 0 ? (bytesProcessed / totalBytes).clamp(0.0, 1.0) : null;
}

/// Outcome of extracting entries from a `.zip` into Dovo's library.
@immutable
final class ZipExtractOutcome {
  const ZipExtractOutcome({
    required this.importedEntries,
    required this.dedupedEntries,
    required this.skippedCount,
    required this.failedCount,
    required this.deletedArchive,
    this.error,
  });

  /// Newly added library entries created during extraction.
  final List<FileEntry> importedEntries;

  /// Existing library entries matched by SHA-256 (avoiding duplicate storage).
  final List<FileEntry> dedupedEntries;

  final int skippedCount;
  final int failedCount;
  final bool deletedArchive;
  final String? error;

  /// All resolved entries (newly imported + existing deduped), preserving order.
  List<FileEntry> get allResolvedEntries => [...importedEntries, ...dedupedEntries];

  bool get ok => failedCount == 0 && (importedEntries.isNotEmpty || dedupedEntries.isNotEmpty);
}

/// Pure-Dart streaming ZIP extractor & Dovo library importer.
final class ZipExtractor {
  const ZipExtractor._();

  /// Extracts [entries] from [source] and imports them into [imports] with
  /// SHA-256 deduplication ([DuplicatePolicy.skip]).
  ///
  /// When [deleteArchiveAfter] is true and extraction succeeds, calls
  /// [onDeleteArchive] (or deletes [localArchiveFile] if provided).
  static Future<ZipExtractOutcome> extractToLibrary({
    required ZipByteSource source,
    required List<ZipEntryInfo> entries,
    required ImportService imports,
    FolderId? targetFolder,
    bool deleteArchiveAfter = false,
    File? localArchiveFile,
    Future<void> Function()? onDeleteArchive,
    void Function(ZipExtractProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (entries.isEmpty) {
      return const ZipExtractOutcome(
        importedEntries: [],
        dedupedEntries: [],
        skippedCount: 0,
        failedCount: 0,
        deletedArchive: false,
        error: 'No supported files to extract.',
      );
    }

    final totalBytes = entries.fold<int>(0, (s, e) => s + e.uncompressedSize);
    var processedBytes = 0;
    final tempDir = await Directory.systemTemp.createTemp('dovo_zip_extract_');
    final imported = <FileEntry>[];
    final deduped = <FileEntry>[];
    var skipped = 0;
    var failed = 0;
    String? lastError;

    try {
      for (var i = 0; i < entries.length; i++) {
        if (isCancelled?.call() ?? false) {
          return ZipExtractOutcome(
            importedEntries: imported,
            dedupedEntries: deduped,
            skippedCount: skipped,
            failedCount: failed,
            deletedArchive: false,
            error: 'Cancelled',
          );
        }

        final entry = entries[i];
        onProgress?.call(
          ZipExtractProgress(
            completedFiles: i,
            totalFiles: entries.length,
            currentFileName: entry.fileName,
            bytesProcessed: processedBytes,
            totalBytes: totalBytes,
          ),
        );

        if (!entry.canExtractNatively) {
          skipped++;
          continue;
        }

        final stagedFile = File(
          p.join(tempDir.path, '${i}_${_safeBaseName(entry.fileName)}'),
        );
        try {
          await extractEntryToFile(
            source,
            entry,
            stagedFile,
            isCancelled: isCancelled,
            onChunkWritten: (delta) {
              processedBytes += delta;
              onProgress?.call(
                ZipExtractProgress(
                  completedFiles: i,
                  totalFiles: entries.length,
                  currentFileName: entry.fileName,
                  bytesProcessed: processedBytes,
                  totalBytes: totalBytes,
                ),
              );
            },
          );

          final importSrc = ImportSource.file(
            stagedFile.path,
            displayName: entry.fileName,
            sizeBytes: entry.uncompressedSize,
            sourceHint: SourceHint.files,
            stagedCopy: true,
          );
          final resultId = imports.enqueue(
            importSrc,
            target: targetFolder,
            duplicates: DuplicatePolicy.skip,
          );
          final result = await imports.result(resultId);
          if (result.state == ImportItemState.done && result.entry != null) {
            imported.add(result.entry!);
          } else if (result.state == ImportItemState.skipped &&
              result.duplicateOf != null) {
            deduped.add(result.duplicateOf!);
            skipped++;
          } else {
            failed++;
            lastError = result.failure?.name ?? 'Import failed';
          }
        } catch (e) {
          failed++;
          lastError = e.toString();
        } finally {
          if (await stagedFile.exists()) {
            await stagedFile.delete().catchError((_) => stagedFile);
          }
        }
      }

      var deletedArchive = false;
      if (deleteArchiveAfter &&
          failed == 0 &&
          (imported.isNotEmpty || deduped.isNotEmpty)) {
        if (onDeleteArchive != null) {
          await onDeleteArchive();
          deletedArchive = true;
        } else if (localArchiveFile != null && await localArchiveFile.exists()) {
          await localArchiveFile.delete();
          deletedArchive = true;
        }
      }

      onProgress?.call(
        ZipExtractProgress(
          completedFiles: entries.length,
          totalFiles: entries.length,
          currentFileName: '',
          bytesProcessed: totalBytes,
          totalBytes: totalBytes,
        ),
      );

      return ZipExtractOutcome(
        importedEntries: imported,
        dedupedEntries: deduped,
        skippedCount: skipped,
        failedCount: failed,
        deletedArchive: deletedArchive,
        error: lastError,
      );
    } finally {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true).catchError((_) => tempDir);
      }
    }
  }

  /// Extracts or streams [videos] in order, merges them into one `.mp4` via
  /// [mergePort], imports the resulting single `.mp4` into [imports], and
  /// cleans up all temporary files (and the archive if [deleteArchiveAfter]).
  static Future<({FileEntry? mergedEntry, bool deletedArchive, bool cancelled, String? error})>
      mergeVideosToLibrary({
    required ZipByteSource source,
    required List<ZipEntryInfo> videos,
    required String archiveTitle,
    required ImportService imports,
    required VideoMergePort mergePort,
    FolderId? targetFolder,
    bool deleteArchiveAfter = false,
    File? localArchiveFile,
    Future<void> Function()? onDeleteArchive,
    void Function(ZipExtractProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (videos.isEmpty) {
      return (mergedEntry: null, deletedArchive: false, cancelled: false, error: 'No videos found.');
    }

    final baseTitle = archiveTitle.replaceAll(RegExp(r'\.(zip|cbz)$', caseSensitive: false), '');
    final tempDir = await Directory.systemTemp.createTemp('dovo_zip_merge_');
    final outputPath = p.join(tempDir.path, '${_safeBaseName(baseTitle)} (Merged).mp4');
    final totalBytes = videos.fold<int>(0, (s, e) => s + e.uncompressedSize);
    final extractedPaths = <String>[];
    final groupKey = 'merge_${DateTime.now().microsecondsSinceEpoch}';

    ({FileEntry? mergedEntry, bool deletedArchive, bool cancelled, String? error}) cancelledOutcome() =>
        (mergedEntry: null, deletedArchive: false, cancelled: true, error: null);

    try {
      if (isCancelled?.call() ?? false) return cancelledOutcome();

      // Fast zero-temp-extract path when all videos are Stored (Method 0):
      // AVURLAsset can read directly from our loopback proxy!
      List<String>? inputUris;
      if (videos.every((v) => v.isStored)) {
        final refs = await ZipStreamProxy.instance.registerMediaSequence(
          source,
          videos,
          archiveTitle: archiveTitle,
          groupKey: groupKey,
          ownSource: false,
        );
        inputUris = [for (final r in refs) r.pathOrUri];
      }

      if (isCancelled?.call() ?? false) return cancelledOutcome();

      if (inputUris != null) {
        final directResult = await mergePort.mergeToMp4(
          inputUris,
          outputPath,
          onProgress: (f) => onProgress?.call(
            ZipExtractProgress(
              completedFiles: (f * videos.length).floor(),
              totalFiles: videos.length,
              currentFileName: 'Merging videos…',
              bytesProcessed: (f * totalBytes).round(),
              totalBytes: totalBytes,
            ),
          ),
        );
        await ZipStreamProxy.instance.releaseGroup(groupKey);
        if (directResult.cancelled || (isCancelled?.call() ?? false)) {
          return cancelledOutcome();
        }
        if (directResult.ok) {
          return await _commitMergedOutput(
            outputPath: outputPath,
            displayName: p.basename(outputPath),
            imports: imports,
            targetFolder: targetFolder,
            deleteArchiveAfter: deleteArchiveAfter,
            localArchiveFile: localArchiveFile,
            onDeleteArchive: onDeleteArchive,
          );
        }
      }

      // Extract videos cleanly to temp files when compressed or direct HTTP
      // merge is unsupported on the host platform.
      var processed = 0;
      for (var i = 0; i < videos.length; i++) {
        if (isCancelled?.call() ?? false) return cancelledOutcome();
        final video = videos[i];
        if (!video.canExtractNatively) {
          return (
            mergedEntry: null,
            deletedArchive: false,
            cancelled: false,
            error: 'Unsupported compression (${video.compressionMethod}) in ${video.fileName}',
          );
        }
        final outFile = File(p.join(tempDir.path, 'part_${i}_${_safeBaseName(video.fileName)}'));
        await extractEntryToFile(
          source,
          video,
          outFile,
          isCancelled: isCancelled,
          onChunkWritten: (delta) {
            processed += delta;
            onProgress?.call(
              ZipExtractProgress(
                completedFiles: i,
                totalFiles: videos.length,
                currentFileName: video.fileName,
                bytesProcessed: (processed * 0.7).round(),
                totalBytes: totalBytes,
              ),
            );
          },
        );
        if (isCancelled?.call() ?? false) return cancelledOutcome();
        extractedPaths.add(outFile.path);
      }

      final mergeResult = await mergePort.mergeToMp4(
        extractedPaths,
        outputPath,
        onProgress: (f) => onProgress?.call(
          ZipExtractProgress(
            completedFiles: videos.length,
            totalFiles: videos.length,
            currentFileName: 'Merging videos…',
            bytesProcessed: (totalBytes * (0.7 + 0.3 * f)).round(),
            totalBytes: totalBytes,
          ),
        ),
      );

      // Remove extracted parts immediately before importing merged file so we
      // never keep temporary duplicate video payloads around.
      for (final path in extractedPaths) {
        final f = File(path);
        if (await f.exists()) await f.delete().catchError((_) => f);
      }

      if (mergeResult.cancelled || (isCancelled?.call() ?? false)) {
        return cancelledOutcome();
      }
      if (!mergeResult.ok) {
        return (
          mergedEntry: null,
          deletedArchive: false,
          cancelled: false,
          error: mergeResult.error ?? 'Could not merge videos.',
        );
      }

      return await _commitMergedOutput(
        outputPath: outputPath,
        displayName: p.basename(outputPath),
        imports: imports,
        targetFolder: targetFolder,
        deleteArchiveAfter: deleteArchiveAfter,
        localArchiveFile: localArchiveFile,
        onDeleteArchive: onDeleteArchive,
      );
    } on _ExtractCancelledException {
      return cancelledOutcome();
    } finally {
      await ZipStreamProxy.instance.releaseGroup(groupKey);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true).catchError((_) => tempDir);
      }
    }
  }

  static Future<({FileEntry? mergedEntry, bool deletedArchive, bool cancelled, String? error})>
      _commitMergedOutput({
    required String outputPath,
    required String displayName,
    required ImportService imports,
    required FolderId? targetFolder,
    required bool deleteArchiveAfter,
    required File? localArchiveFile,
    required Future<void> Function()? onDeleteArchive,
  }) async {
    final file = File(outputPath);
    final stat = await file.stat();
    final id = imports.enqueue(
      ImportSource.file(
        outputPath,
        displayName: displayName,
        sizeBytes: stat.size,
        sourceHint: SourceHint.files,
        stagedCopy: true,
      ),
      target: targetFolder,
      duplicates: DuplicatePolicy.skip,
    );
    final result = await imports.result(id);
    final resolved = result.entry ?? result.duplicateOf;
    if (resolved == null) {
      return (
        mergedEntry: null,
        deletedArchive: false,
        cancelled: false,
        error: result.failure?.name ?? 'Failed to import merged MP4',
      );
    }
    var deletedArchive = false;
    if (deleteArchiveAfter) {
      if (onDeleteArchive != null) {
        await onDeleteArchive();
        deletedArchive = true;
      } else if (localArchiveFile != null && await localArchiveFile.exists()) {
        await localArchiveFile.delete();
        deletedArchive = true;
      }
    }
    return (mergedEntry: resolved, deletedArchive: deletedArchive, cancelled: false, error: null);
  }

  /// Streams one entry (`Method 0` or raw `Method 8` Deflate) out of [source]
  /// into [destination] in bounded memory chunks and checks CRC-32.
  static Future<void> extractEntryToFile(
    ZipByteSource source,
    ZipEntryInfo entry,
    File destination, {
    void Function(int uncompressedBytesDelta)? onChunkWritten,
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() ?? false) throw const _ExtractCancelledException();
    if (!entry.canExtractNatively) {
      throw ZipInspectException(
        entry.isEncrypted
            ? 'Archive entry "${entry.fileName}" is password-protected'
            : 'Unsupported ZIP compression method ${entry.compressionMethod}',
      );
    }
    final dataOffset = await ZipInspector.resolveDataOffset(source, entry);
    await destination.parent.create(recursive: true);
    final sink = destination.openWrite();
    final crc = _RunningCrc32();
    var cancelled = false;

    try {
      if (entry.compressionMethod == 0) {
        await for (final chunk
            in source.streamRange(dataOffset, entry.compressedSize)) {
          if (isCancelled?.call() ?? false) {
            cancelled = true;
            break;
          }
          crc.add(chunk);
          sink.add(chunk);
          onChunkWritten?.call(chunk.length);
        }
      } else if (entry.compressionMethod == 8) {
        final filter = RawZLibFilter.inflateFilter(raw: true);
        await for (final compressedChunk
            in source.streamRange(dataOffset, entry.compressedSize)) {
          if (isCancelled?.call() ?? false) {
            cancelled = true;
            break;
          }
          filter.process(compressedChunk, 0, compressedChunk.length);
          List<int>? out;
          while ((out = filter.processed(flush: false)) != null) {
            if (out!.isEmpty) break;
            final bytes = out is Uint8List ? out : Uint8List.fromList(out);
            crc.add(bytes);
            sink.add(bytes);
            onChunkWritten?.call(bytes.length);
          }
        }
        if (!cancelled) {
          List<int>? tail;
          while ((tail = filter.processed(end: true)) != null) {
            if (tail!.isEmpty) break;
            final bytes = tail is Uint8List ? tail : Uint8List.fromList(tail);
            crc.add(bytes);
            sink.add(bytes);
            onChunkWritten?.call(bytes.length);
          }
        }
      }
      if (!cancelled) {
        await sink.flush();
      }
    } finally {
      await sink.close();
      if (cancelled && await destination.exists()) {
        await destination.delete().catchError((_) => destination);
      }
    }
    if (cancelled) throw const _ExtractCancelledException();

    if (entry.crc32 != 0 && crc.value != entry.crc32) {
      if (await destination.exists()) {
        await destination.delete().catchError((_) => destination);
      }
      throw ZipInspectException(
        'CRC mismatch while extracting "${entry.fileName}"',
      );
    }
  }

  static String _safeBaseName(String name) {
    final cleaned = p.basename(name).replaceAll(RegExp(r'[^a-zA-Z0-9._ -]'), '_');
    return cleaned.isEmpty ? 'file' : cleaned;
  }
}

final class _ExtractCancelledException implements Exception {
  const _ExtractCancelledException();
}

final class _RunningCrc32 {
  static final List<int> _table = List<int>.generate(256, (i) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    return c;
  }, growable: false);

  int _crc = 0xffffffff;

  void add(Uint8List bytes) {
    var crc = _crc;
    for (var i = 0; i < bytes.length; i++) {
      crc = _table[(crc ^ bytes[i]) & 0xff] ^ (crc >>> 8);
    }
    _crc = crc;
  }

  int get value => (~_crc) & 0xffffffff;
}

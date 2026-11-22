import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'media_inspector.dart' show MediaInspectorException;

/// The kinds of document Media info describes.
enum DocumentFileType {
  pdf('PDF document'),
  word('Word document'),
  spreadsheet('Spreadsheet'),
  presentation('Presentation'),
  text('Text file'),
  epub('ePub book'),
  other('Document');

  const DocumentFileType(this.label);

  final String label;
}

/// What Media info could read from a document. Fields the file doesn't state are null.
@immutable
class DocumentFileInfo {
  const DocumentFileInfo({
    required this.path,
    required this.fileName,
    required this.sizeBytes,
    required this.type,
    required this.typeLabel,
    this.modified,
    this.pdfVersion,
    this.pageCount,
    this.pageWidth,
    this.pageHeight,
    this.title,
    this.author,
    this.subject,
    this.keywords,
    this.creator,
    this.producer,
    this.createdAt,
    this.modifiedAt,
    this.encrypted,
    this.locked,
    this.allowsCopying,
    this.allowsPrinting,
    this.hasText,
    this.hasOutline,
    this.hasForms,
    this.annotationCount,
    this.pagesChecked,
    this.wordCount,
    this.lineCount,
    this.characterCount,
    this.slideCount,
    this.sheetCount,
    this.language,
    this.warnings = const [],
  });

  final String path;
  final String fileName;
  final int sizeBytes;

  /// The file's own modification time (the file system's, not the document's metadata).
  final DateTime? modified;
  final DocumentFileType type;

  /// `PDF document`, `Word document (DOCX)`, `Markdown text`.
  final String typeLabel;

  /// `1.7`.
  final String? pdfVersion;
  final int? pageCount;

  /// The first page's size in points (1/72 inch), as displayed (rotation applied).
  final double? pageWidth;
  final double? pageHeight;

  final String? title;
  final String? author;
  final String? subject;
  final String? keywords;

  /// The app the document was made in.
  final String? creator;

  /// The library or app that wrote the PDF.
  final String? producer;

  /// The document's own creation and modification dates, from its metadata.
  final DateTime? createdAt;
  final DateTime? modifiedAt;

  final bool? encrypted;

  /// A password is needed to open it.
  final bool? locked;
  final bool? allowsCopying;
  final bool? allowsPrinting;

  /// The pages checked have selectable text (false: probably scanned images).
  final bool? hasText;
  final bool? hasOutline;
  final bool? hasForms;

  /// Comments, highlights and other markup (links and form fields aren't counted).
  final int? annotationCount;

  /// How many pages [annotationCount] and [hasForms] looked at, when not all of them.
  final int? pagesChecked;
  final int? wordCount;
  final int? lineCount;
  final int? characterCount;
  final int? slideCount;
  final int? sheetCount;

  /// The language the document declares (`en-GB`).
  final String? language;

  /// User-facing notes about anything that couldn't be read.
  final List<String> warnings;

  /// This info with the details the native PDF reader (PDFKit) returned.
  DocumentFileInfo withPdfDetails(Map<Object?, Object?> map) {
    String? text(String key) {
      final value = map[key];
      if (value is! String) return null;
      final trimmed = value.replaceAll('\u0000', '').trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    double? number(String key) {
      final value = map[key];
      return value is num && value.isFinite ? value.toDouble() : null;
    }

    bool? flag(String key) => map[key] is bool ? map[key] as bool : null;

    DateTime? date(String key) {
      final ms = number(key);
      return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms.round(), isUtc: true);
    }

    final major = number('majorVersion')?.round();
    final minor = number('minorVersion')?.round();
    final width = number('pageWidth');
    final height = number('pageHeight');
    final rotation = number('pageRotation')?.round() ?? 0;
    final turned = rotation % 180 != 0;
    return DocumentFileInfo(
      path: path,
      fileName: fileName,
      sizeBytes: sizeBytes,
      type: type,
      typeLabel: typeLabel,
      modified: modified,
      pdfVersion: major != null && major > 0 && minor != null ? '$major.$minor' : pdfVersion,
      pageCount: number('pageCount')?.round() ?? pageCount,
      pageWidth: turned ? height : width,
      pageHeight: turned ? width : height,
      title: text('title') ?? title,
      author: text('author') ?? author,
      subject: text('subject') ?? subject,
      keywords: text('keywords') ?? keywords,
      creator: text('creator') ?? creator,
      producer: text('producer') ?? producer,
      createdAt: date('creationDate') ?? createdAt,
      modifiedAt: date('modificationDate') ?? modifiedAt,
      encrypted: flag('encrypted') ?? encrypted,
      locked: flag('locked') ?? locked,
      allowsCopying: flag('allowsCopying') ?? allowsCopying,
      allowsPrinting: flag('allowsPrinting') ?? allowsPrinting,
      hasText: flag('hasText') ?? hasText,
      hasOutline: flag('hasOutline') ?? hasOutline,
      hasForms: flag('hasForms') ?? hasForms,
      annotationCount: number('annotationCount')?.round() ?? annotationCount,
      pagesChecked: number('pagesChecked')?.round() ?? pagesChecked,
      wordCount: wordCount,
      lineCount: lineCount,
      characterCount: characterCount,
      slideCount: slideCount,
      sheetCount: sheetCount,
      language: language,
      warnings: warnings,
    );
  }
}

/// Reads the type, metadata and cheap counts of a document without rendering it.
///
/// Office Open XML files (DOCX, XLSX, PPTX) give their title, author, dates and page, word or slide
/// counts from `docProps`; ePub books their title and author; text files their word, line and
/// character counts. PDFs get their version here and the rest from PDFKit
/// ([DocumentFileInfo.withPdfDetails]). Never throws for a damaged file: what was readable comes
/// back with [DocumentFileInfo.warnings].
class DocumentInspector {
  const DocumentInspector();

  /// Text files larger than this are not counted.
  static const int maxCountedTextBytes = 8 * 1024 * 1024;

  /// Inspects [path] on a background isolate. Throws [MediaInspectorException] only when the file
  /// can't be opened.
  Future<DocumentFileInfo> inspect(String path) async {
    final result = await Isolate.run(() {
      try {
        return (info: inspectSync(path), error: null);
      } on MediaInspectorException catch (e) {
        return (info: null, error: e.message);
      }
    }, debugName: 'DocumentInspector');
    final error = result.error;
    if (error != null) throw MediaInspectorException(error);
    return result.info!;
  }

  /// [inspect] on the calling isolate.
  DocumentFileInfo inspectSync(String path) {
    final file = File(path);
    final int size;
    final DateTime? modified;
    try {
      if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
        throw const MediaInspectorException("This file isn't available. It may have been moved or deleted.");
      }
      size = file.lengthSync();
      modified = _tryOrNull(file.lastModifiedSync);
    } on FileSystemException {
      throw const MediaInspectorException("Couldn't open this file.");
    }
    final name = p.basename(path);
    final ext = documentFileExtensionOf(name);
    var type = documentFileTypeOf(ext);
    RandomAccessFile? raf;
    try {
      raf = file.openSync();
      final head = raf.readSync(math.min(size, 1024));
      if (_startsWith(head, '%PDF-')) type = DocumentFileType.pdf;
      final base = DocumentFileInfo(
        path: path,
        fileName: name,
        sizeBytes: size,
        modified: modified,
        type: type,
        typeLabel: documentFileTypeLabel(type, ext),
      );
      if (size == 0) {
        return _withWarnings(base, ['This file is empty.']);
      }
      switch (type) {
        case DocumentFileType.pdf:
          final version = RegExp(r'^%PDF-(\d\.\d)').firstMatch(latin1.decode(head.sublist(0, math.min(16, head.length))));
          return _copy(base, pdfVersion: version?[1]);
        case DocumentFileType.word || DocumentFileType.spreadsheet || DocumentFileType.presentation:
          if (!_startsWith(head, 'PK')) return base; // DOC, XLS and PPT (OLE files): type, size and dates.
          return _readOoxml(base, _ZipReader(raf, size));
        case DocumentFileType.epub:
          return _readEpub(base, _ZipReader(raf, size));
        case DocumentFileType.text:
          if (size > maxCountedTextBytes) return base;
          raf.setPositionSync(0);
          return _countText(base, utf8.decode(raf.readSync(size), allowMalformed: true));
        case DocumentFileType.other:
          return base;
      }
    } catch (e) {
      debugPrint('[DocumentInspector] read failed: ${e.runtimeType}');
      return _withWarnings(
        DocumentFileInfo(path: path, fileName: name, sizeBytes: size, modified: modified, type: type, typeLabel: documentFileTypeLabel(type, ext)),
        const ["Part of this file couldn't be read. It may be damaged or incomplete."],
      );
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
  }

  DocumentFileInfo _readOoxml(DocumentFileInfo base, _ZipReader zip) {
    final core = zip.text('docProps/core.xml');
    final app = zip.text('docProps/app.xml');
    int? count(String? xml, String tag) {
      final value = _xmlValue(xml, tag);
      final n = value == null ? null : int.tryParse(value);
      return n == null || n < 0 ? null : n;
    }

    int? sheets;
    if (base.type == DocumentFileType.spreadsheet) {
      final workbook = zip.text('xl/workbook.xml');
      if (workbook != null) sheets = RegExp(r'<(?:\w+:)?sheet\b').allMatches(workbook).length;
    }
    final application = _xmlValue(app, 'Application');
    final version = _xmlValue(app, 'AppVersion');
    return _copy(
      base,
      title: _xmlValue(core, 'title'),
      author: _xmlValue(core, 'creator'),
      subject: _xmlValue(core, 'subject'),
      keywords: _xmlValue(core, 'keywords'),
      creator: application == null ? null : (version == null ? application : '$application $version'),
      createdAt: DateTime.tryParse(_xmlValue(core, 'created') ?? ''),
      modifiedAt: DateTime.tryParse(_xmlValue(core, 'modified') ?? ''),
      language: _xmlValue(core, 'language'),
      pageCount: base.type == DocumentFileType.word ? count(app, 'Pages') : null,
      wordCount: base.type == DocumentFileType.word ? count(app, 'Words') : null,
      characterCount: base.type == DocumentFileType.word ? count(app, 'Characters') : null,
      lineCount: base.type == DocumentFileType.word ? count(app, 'Lines') : null,
      slideCount: base.type == DocumentFileType.presentation ? count(app, 'Slides') : null,
      sheetCount: sheets,
      warnings: core == null && app == null ? const ['This document has no details saved in it.'] : const [],
    );
  }

  DocumentFileInfo _readEpub(DocumentFileInfo base, _ZipReader zip) {
    final container = zip.text('META-INF/container.xml');
    final opfPath = container == null ? null : RegExp(r'full-path="([^"]+)"').firstMatch(container)?[1];
    final opf = opfPath == null ? null : zip.text(opfPath);
    if (opf == null) return _withWarnings(base, const ["This book's details couldn't be read."]);
    return _copy(
      base,
      title: _xmlValue(opf, 'title'),
      author: _xmlValue(opf, 'creator'),
      subject: _xmlValue(opf, 'subject'),
      creator: _xmlValue(opf, 'publisher'),
      createdAt: DateTime.tryParse(_xmlValue(opf, 'date') ?? ''),
      language: _xmlValue(opf, 'language'),
    );
  }

  DocumentFileInfo _countText(DocumentFileInfo base, String text) {
    final body = text.startsWith('﻿') ? text.substring(1) : text;
    final words = RegExp(r'\S+').allMatches(body).length;
    var lines = body.isEmpty ? 0 : '\n'.allMatches(body).length + 1;
    if (body.endsWith('\n')) lines--;
    return _copy(base, wordCount: words, lineCount: lines, characterCount: body.runes.length);
  }
}

/// The lower-case extension of [name] without the dot; '' when it has none.
String documentFileExtensionOf(String name) {
  final dot = name.lastIndexOf('.');
  return dot <= 0 || dot == name.length - 1 ? '' : name.substring(dot + 1).toLowerCase();
}

/// Document extensions Media info treats as documents.
const Map<String, DocumentFileType> documentFileExtensions = {
  'pdf': DocumentFileType.pdf,
  'doc': DocumentFileType.word,
  'docx': DocumentFileType.word,
  'docm': DocumentFileType.word,
  'odt': DocumentFileType.word,
  'rtf': DocumentFileType.word,
  'pages': DocumentFileType.word,
  'xls': DocumentFileType.spreadsheet,
  'xlsx': DocumentFileType.spreadsheet,
  'xlsm': DocumentFileType.spreadsheet,
  'ods': DocumentFileType.spreadsheet,
  'numbers': DocumentFileType.spreadsheet,
  'ppt': DocumentFileType.presentation,
  'pptx': DocumentFileType.presentation,
  'odp': DocumentFileType.presentation,
  'key': DocumentFileType.presentation,
  'txt': DocumentFileType.text,
  'text': DocumentFileType.text,
  'md': DocumentFileType.text,
  'markdown': DocumentFileType.text,
  'csv': DocumentFileType.text,
  'tsv': DocumentFileType.text,
  'json': DocumentFileType.text,
  'xml': DocumentFileType.text,
  'log': DocumentFileType.text,
  'srt': DocumentFileType.text,
  'vtt': DocumentFileType.text,
  'epub': DocumentFileType.epub,
};

/// The type of a document with extension [ext]; [DocumentFileType.other] when unknown.
DocumentFileType documentFileTypeOf(String ext) => documentFileExtensions[ext] ?? DocumentFileType.other;

/// `Word document (DOCX)`, `Markdown text`, `PDF document`.
String documentFileTypeLabel(DocumentFileType type, String ext) {
  final special = switch (ext) {
    'md' || 'markdown' => 'Markdown text',
    'csv' => 'CSV table',
    'tsv' => 'Tab-separated table',
    'json' => 'JSON text',
    'xml' => 'XML text',
    'srt' || 'vtt' => 'Subtitle text (${ext.toUpperCase()})',
    'rtf' => 'Rich text (RTF)',
    'pages' => 'Pages document',
    'numbers' => 'Numbers spreadsheet',
    'key' => 'Keynote presentation',
    _ => null,
  };
  if (special != null) return special;
  if (type == DocumentFileType.pdf || type == DocumentFileType.epub || ext.isEmpty) return type.label;
  if (type == DocumentFileType.other) return '${ext.toUpperCase()} file';
  return '${type.label} (${ext.toUpperCase()})';
}

T? _tryOrNull<T>(T Function() read) {
  try {
    return read();
  } catch (_) {
    return null;
  }
}

bool _startsWith(List<int> bytes, String prefix) {
  if (bytes.length < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix.codeUnitAt(i)) return false;
  }
  return true;
}

/// The text of the first `<tag>` or `<ns:tag>` element in [xml], unescaped; null when absent.
String? _xmlValue(String? xml, String tag) {
  if (xml == null) return null;
  final m = RegExp('<(?:[\\w-]+:)?$tag(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[\\w-]+:)?$tag>').firstMatch(xml);
  if (m == null) return null;
  final value = m[1]!
      .replaceAll(RegExp(r'<!\[CDATA\[|\]\]>'), '')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&')
      .trim();
  return value.isEmpty ? null : value;
}

DocumentFileInfo _withWarnings(DocumentFileInfo base, List<String> warnings) => _copy(base, warnings: warnings);

DocumentFileInfo _copy(
  DocumentFileInfo b, {
  String? pdfVersion,
  int? pageCount,
  String? title,
  String? author,
  String? subject,
  String? keywords,
  String? creator,
  DateTime? createdAt,
  DateTime? modifiedAt,
  int? wordCount,
  int? lineCount,
  int? characterCount,
  int? slideCount,
  int? sheetCount,
  String? language,
  List<String>? warnings,
}) =>
    DocumentFileInfo(
      path: b.path,
      fileName: b.fileName,
      sizeBytes: b.sizeBytes,
      modified: b.modified,
      type: b.type,
      typeLabel: b.typeLabel,
      pdfVersion: pdfVersion ?? b.pdfVersion,
      pageCount: pageCount ?? b.pageCount,
      title: title ?? b.title,
      author: author ?? b.author,
      subject: subject ?? b.subject,
      keywords: keywords ?? b.keywords,
      creator: creator ?? b.creator,
      createdAt: createdAt ?? b.createdAt,
      modifiedAt: modifiedAt ?? b.modifiedAt,
      wordCount: wordCount ?? b.wordCount,
      lineCount: lineCount ?? b.lineCount,
      characterCount: characterCount ?? b.characterCount,
      slideCount: slideCount ?? b.slideCount,
      sheetCount: sheetCount ?? b.sheetCount,
      language: language ?? b.language,
      warnings: warnings ?? b.warnings,
    );

/// Just enough of ZIP to read a few small entries of a document package (stored or deflated).
class _ZipReader {
  _ZipReader(this._file, this._size) {
    _readDirectory();
  }

  final RandomAccessFile _file;
  final int _size;
  final Map<String, ({int method, int compressedSize, int size, int localHeader})> _entries = {};

  static const _maxEntryBytes = 4 * 1024 * 1024;

  Uint8List _read(int offset, int count) {
    _file.setPositionSync(offset);
    return _file.readSync(count);
  }

  void _readDirectory() {
    // The end-of-central-directory record sits in the last 64 KB (its comment is at most 65535 bytes).
    final tailLength = math.min(_size, 65557);
    final tail = _read(_size - tailLength, tailLength);
    var eocd = -1;
    for (var i = tail.length - 22; i >= 0; i--) {
      if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) throw const FormatException('no zip directory');
    final view = ByteData.sublistView(tail);
    final count = view.getUint16(eocd + 10, Endian.little);
    final dirSize = view.getUint32(eocd + 12, Endian.little);
    final dirOffset = view.getUint32(eocd + 16, Endian.little);
    if (dirOffset + dirSize > _size || dirSize > 16 * 1024 * 1024) throw const FormatException('bad zip directory');
    final dir = _read(dirOffset, dirSize);
    final d = ByteData.sublistView(dir);
    var pos = 0;
    for (var i = 0; i < count && pos + 46 <= dir.length; i++) {
      if (d.getUint32(pos, Endian.little) != 0x02014B50) break;
      final method = d.getUint16(pos + 10, Endian.little);
      final compressed = d.getUint32(pos + 20, Endian.little);
      final size = d.getUint32(pos + 24, Endian.little);
      final nameLength = d.getUint16(pos + 28, Endian.little);
      final extraLength = d.getUint16(pos + 30, Endian.little);
      final commentLength = d.getUint16(pos + 32, Endian.little);
      final local = d.getUint32(pos + 42, Endian.little);
      if (pos + 46 + nameLength > dir.length) break;
      final name = utf8.decode(Uint8List.sublistView(dir, pos + 46, pos + 46 + nameLength), allowMalformed: true);
      _entries[name] = (method: method, compressedSize: compressed, size: size, localHeader: local);
      pos += 46 + nameLength + extraLength + commentLength;
    }
  }

  /// The UTF-8 text of entry [name]; null when it's missing, too large or can't be unpacked.
  String? text(String name) {
    final entry = _entries[name];
    if (entry == null || entry.size > _maxEntryBytes || entry.compressedSize > _maxEntryBytes) return null;
    try {
      final header = ByteData.sublistView(_read(entry.localHeader, 30));
      if (header.getUint32(0, Endian.little) != 0x04034B50) return null;
      final start = entry.localHeader + 30 + header.getUint16(26, Endian.little) + header.getUint16(28, Endian.little);
      final data = _read(start, entry.compressedSize);
      final bytes = switch (entry.method) {
        0 => data,
        8 => ZLibDecoder(raw: true).convert(data),
        _ => null,
      };
      return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }
}

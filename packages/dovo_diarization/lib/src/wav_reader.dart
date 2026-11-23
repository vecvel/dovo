// OWNER: AIS-45
//
// Reads the v1.1 speech WAV (16 kHz mono PCM s16, D-28) block by block into float samples, so a
// long file is never held whole in memory (AIS-44 §6.2: one buffer per ~10-minute block). Also
// accepts 32-bit float and WAVE_FORMAT_EXTENSIBLE with either subformat. Errors never carry the
// path (rule 30).

import 'dart:io';
import 'dart:typed_data';

import 'diarization_api.dart';

/// The sample rate sherpa-onnx's diarization models expect.
const int diarizationSampleRate = 16000;

const int _pcm = 1;
const int _float = 3;
const int _extensible = 0xFFFE;

/// The layout of a readable speech WAV.
final class WavInfo {
  /// Creates the record.
  const WavInfo({required this.sampleRate, required this.bitsPerSample, required this.isFloat, required this.dataOffset, required this.frameCount});

  /// Samples per second.
  final int sampleRate;

  /// 16 (PCM) or 32 (float).
  final int bitsPerSample;

  /// Whether samples are IEEE floats.
  final bool isFloat;

  /// Byte offset of the first sample.
  final int dataOffset;

  /// Number of samples (mono).
  final int frameCount;

  /// Bytes per sample.
  int get bytesPerSample => bitsPerSample ~/ 8;

  /// Length in microseconds.
  int get durationUs => frameCount * 1000000 ~/ sampleRate;
}

/// Block reader over one speech WAV.
final class WavBlockReader {
  WavBlockReader._(this._file, this.info);

  final RandomAccessFile _file;

  /// The parsed header.
  final WavInfo info;

  /// Opens [path]; throws [DiarizationFailure] (`audioUnreadable` / `audioUnsupported`).
  static WavBlockReader open(String path) {
    final RandomAccessFile file;
    try {
      file = File(path).openSync();
    } on FileSystemException {
      throw const DiarizationFailure(DiarizationFailureKind.audioUnreadable);
    }
    try {
      return WavBlockReader._(file, _parse(file));
    } on Object {
      file.closeSync();
      rethrow;
    }
  }

  /// Reads [count] samples from sample [start] as floats in −1..1.
  Float32List read(int start, int count) {
    if (start < 0 || count < 0 || start + count > info.frameCount) throw RangeError('block outside the data chunk');
    final out = Float32List(count);
    const chunkSamples = 1 << 16;
    var done = 0;
    try {
      _file.setPositionSync(info.dataOffset + start * info.bytesPerSample);
      while (done < count) {
        final n = (count - done) < chunkSamples ? count - done : chunkSamples;
        final bytes = _file.readSync(n * info.bytesPerSample);
        if (bytes.length != n * info.bytesPerSample) throw const DiarizationFailure(DiarizationFailureKind.audioUnreadable);
        final data = ByteData.sublistView(bytes);
        if (info.isFloat) {
          for (var i = 0; i < n; i++) {
            out[done + i] = data.getFloat32(i * 4, Endian.little);
          }
        } else {
          for (var i = 0; i < n; i++) {
            out[done + i] = data.getInt16(i * 2, Endian.little) / 32768.0;
          }
        }
        done += n;
      }
    } on FileSystemException {
      throw const DiarizationFailure(DiarizationFailureKind.audioUnreadable);
    }
    return out;
  }

  /// Closes the file.
  void close() => _file.closeSync();

  static WavInfo _parse(RandomAccessFile file) {
    final int length;
    try {
      length = file.lengthSync();
    } on FileSystemException {
      throw const DiarizationFailure(DiarizationFailureKind.audioUnreadable);
    }
    Uint8List readAt(int pos, int n) {
      file.setPositionSync(pos);
      final b = file.readSync(n);
      if (b.length != n) throw const DiarizationFailure(DiarizationFailureKind.audioUnsupported);
      return b;
    }

    if (length < 12) throw const DiarizationFailure(DiarizationFailureKind.audioUnsupported);
    final riff = readAt(0, 12);
    if (String.fromCharCodes(riff, 0, 4) != 'RIFF' || String.fromCharCodes(riff, 8, 12) != 'WAVE') {
      throw const DiarizationFailure(DiarizationFailureKind.audioUnsupported);
    }
    int? format;
    int? channels;
    int? rate;
    int? bits;
    int? dataOffset;
    int? dataSize;
    var pos = 12;
    while (pos + 8 <= length) {
      final head = ByteData.sublistView(readAt(pos, 8));
      final id = String.fromCharCodes(Uint8List.sublistView(head, 0, 4));
      final size = head.getUint32(4, Endian.little);
      final body = pos + 8;
      if (id == 'fmt ') {
        if (size < 16) throw const DiarizationFailure(DiarizationFailureKind.audioUnsupported);
        final fmt = ByteData.sublistView(readAt(body, size >= 40 ? 40 : 16));
        format = fmt.getUint16(0, Endian.little);
        channels = fmt.getUint16(2, Endian.little);
        rate = fmt.getUint32(4, Endian.little);
        bits = fmt.getUint16(14, Endian.little);
        if (format == _extensible && size >= 40) format = fmt.getUint16(24, Endian.little);
      } else if (id == 'data') {
        dataOffset = body;
        // Streaming writers leave 0 or 0xFFFFFFFF; the data then runs to the end of the file.
        final rest = length - body;
        dataSize = (size == 0 || size == 0xFFFFFFFF || size > rest) ? rest : size;
        break;
      }
      pos = body + size + (size.isOdd ? 1 : 0);
    }
    if (format == null || dataOffset == null || dataSize == null) throw const DiarizationFailure(DiarizationFailureKind.audioUnsupported);
    final isFloat = format == _float && bits == 32;
    final isPcm16 = format == _pcm && bits == 16;
    if (!(isFloat || isPcm16) || channels != 1 || rate != diarizationSampleRate) {
      throw const DiarizationFailure(DiarizationFailureKind.audioUnsupported);
    }
    final bytesPerSample = bits! ~/ 8;
    return WavInfo(sampleRate: rate!, bitsPerSample: bits, isFloat: isFloat, dataOffset: dataOffset, frameCount: dataSize ~/ bytesPerSample);
  }
}

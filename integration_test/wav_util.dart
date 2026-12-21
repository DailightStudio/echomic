import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// 44-byte WAV header for [dataBytes] of sample data: PCM16 by default, [format] 3 with [bits] 32 is float.
Uint8List wavHeader(int rate, int channels, int dataBytes,
    {int format = 1, int bits = 16}) {
  final b = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, 36 + dataBytes, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, format, Endian.little); // 1 = PCM, 3 = float
  b.setUint16(22, channels, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * channels * bits ~/ 8, Endian.little);
  b.setUint16(32, channels * bits ~/ 8, Endian.little);
  b.setUint16(34, bits, Endian.little);
  tag(36, 'data');
  b.setUint32(40, dataBytes, Endian.little);
  return b.buffer.asUint8List();
}

/// One second of a 440 Hz sine (PCM16, interleaved). 440 whole cycles per second, so
/// repeating the block gives a seamless tone of any whole number of seconds.
Uint8List sineSecond(int rate, int channels, {double amp = 0.5}) {
  final b = ByteData(rate * channels * 2);
  for (var i = 0; i < rate; i++) {
    final v = (math.sin(2 * math.pi * 440 * i / rate) * amp * 32767).round();
    for (var c = 0; c < channels; c++) {
      b.setInt16((i * channels + c) * 2, v, Endian.little);
    }
  }
  return b.buffer.asUint8List();
}

/// Writes [seconds] of sine to [path] and returns the file.
File writeSineWav(String path,
    {required int rate, required int channels, required int seconds}) {
  final block = sineSecond(rate, channels);
  final f = File(path);
  final raf = f.openSync(mode: FileMode.write);
  try {
    raf.writeFromSync(wavHeader(rate, channels, block.length * seconds));
    for (var s = 0; s < seconds; s++) {
      raf.writeFromSync(block);
    }
  } finally {
    raf.closeSync();
  }
  return f;
}

/// Mono 32-bit float WAV of [samples] (which may hold inf and NaN, a valid float WAV can).
File writeFloatWav(String path, Float32List samples, {int rate = 44100}) {
  final data = samples.buffer.asUint8List(samples.offsetInBytes, samples.lengthInBytes);
  return File(path)
    ..writeAsBytesSync(
        [...wavHeader(rate, 1, data.length, format: 3, bits: 32), ...data]);
}

/// A valid WAV header with no samples at all.
File writeEmptyWav(String path, {int rate = 44100, int channels = 1}) =>
    File(path)..writeAsBytesSync(wavHeader(rate, channels, 0));

class WavInfo {
  const WavInfo({
    required this.formatTag,
    required this.channels,
    required this.rate,
    required this.bits,
    required this.dataOffset,
    required this.dataBytes,
    required this.fileBytes,
    required this.peak,
  });

  final int formatTag;
  final int channels;
  final int rate;
  final int bits;
  final int dataOffset;

  /// Size declared by the `data` chunk.
  final int dataBytes;
  final int fileBytes;

  /// Largest |sample| as a fraction of full scale (PCM16 only, else -1).
  final double peak;

  int get frames => dataBytes ~/ (channels * bits ~/ 8);
  double get seconds => frames / rate;

  /// The data chunk declares exactly the bytes that follow it (one pad byte allowed).
  bool get sizeConsistent {
    final left = fileBytes - dataOffset;
    return dataBytes <= left && left - dataBytes <= 1;
  }
}

/// Parses the RIFF chunks of [path]; throws [FormatException] when it is not a WAV.
WavInfo parseWav(String path) {
  final bytes = File(path).readAsBytesSync();
  final b = ByteData.sublistView(bytes);
  String tag(int at) => String.fromCharCodes(bytes.sublist(at, at + 4));
  if (bytes.length < 12 || tag(0) != 'RIFF' || tag(8) != 'WAVE') {
    throw FormatException('not a RIFF/WAVE file: $path (${bytes.length} bytes)');
  }
  int? fmtTag, ch, rate, bits;
  var pos = 12;
  while (pos + 8 <= bytes.length) {
    final id = tag(pos);
    final size = b.getUint32(pos + 4, Endian.little);
    if (id == 'fmt ') {
      fmtTag = b.getUint16(pos + 8, Endian.little);
      ch = b.getUint16(pos + 10, Endian.little);
      rate = b.getUint32(pos + 12, Endian.little);
      bits = b.getUint16(pos + 22, Endian.little);
    } else if (id == 'data') {
      if (fmtTag == null) throw const FormatException('data before fmt');
      final start = pos + 8;
      final avail = math.min(size, bytes.length - start);
      var peak = -1.0;
      if (fmtTag == 1 && bits == 16) {
        var m = 0;
        for (var o = start; o + 2 <= start + avail; o += 2) {
          final v = b.getInt16(o, Endian.little).abs();
          if (v > m) m = v;
        }
        peak = m / 32768;
      }
      return WavInfo(
        formatTag: fmtTag,
        channels: ch!,
        rate: rate!,
        bits: bits!,
        dataOffset: start,
        dataBytes: size,
        fileBytes: bytes.length,
        peak: peak,
      );
    }
    pos += 8 + size + (size & 1);
  }
  throw FormatException('no data chunk: $path');
}

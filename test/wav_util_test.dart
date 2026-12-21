import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../integration_test/wav_util.dart';

// The simulator tests trust this writer / parser; check them on the host first.
void main() {
  test('writeSineWav output parses back with the written shape', () {
    final dir = Directory.systemTemp.createTempSync('wav_util');
    addTearDown(() => dir.deleteSync(recursive: true));
    final f = writeSineWav('${dir.path}/s.wav',
        rate: 48000, channels: 2, seconds: 3);
    final w = parseWav(f.path);
    expect((w.formatTag, w.channels, w.rate, w.bits), (1, 2, 48000, 16));
    expect(w.frames, 3 * 48000);
    expect(w.seconds, 3.0);
    expect(w.sizeConsistent, isTrue);
    expect(w.peak, closeTo(0.5, 0.01));
  });

  test('empty and non-wav files', () {
    final dir = Directory.systemTemp.createTempSync('wav_util');
    addTearDown(() => dir.deleteSync(recursive: true));
    expect(parseWav(writeEmptyWav('${dir.path}/e.wav').path).frames, 0);
    final junk = File('${dir.path}/j.wav')..writeAsStringSync('not audio at all');
    expect(() => parseWav(junk.path), throwsFormatException);
  });
}

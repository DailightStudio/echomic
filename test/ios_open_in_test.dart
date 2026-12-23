import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// "Open in echomic" is declared exactly when release builds offer MR: with MR
/// hidden nothing listens for the import, so an opened file only piles up.
void main() {
  test('Info.plist declares document types only while MR is offered', () {
    final plist = File('ios/Runner/Info.plist').readAsStringSync();
    final swift = File('ios/Runner/AudioEnginePlugin.swift').readAsStringSync();

    final start = swift.indexOf('case "mrSupported":');
    expect(start, isNonNegative);
    final body = swift.substring(start, swift.indexOf('case "mrLoad":', start));
    final hidden =
        RegExp(r'#if DEBUG[\s\S]*?#else\s+result\(false\)').hasMatch(body);

    expect(plist.contains('<key>CFBundleDocumentTypes</key>'), !hidden);
  });
}

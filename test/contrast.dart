import 'dart:math' as math;

import 'package:echomic/waveform.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

/// WCAG relative luminance (opaque colours).
double luminance(Color c) {
  double lin(double v) =>
      v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
}

/// WCAG contrast ratio between two opaque colours.
double contrast(Color a, Color b) {
  final la = luminance(a), lb = luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// The unplayed bars of [p] must stand out from the played neon (the body) and
/// from every background in [backgrounds] (the outline), at 3:1 each (WCAG 1.4.11).
void expectWaveformReadable(WaveformPainter p, List<Color> backgrounds) {
  final edge = p.unplayedEdge;
  expect(edge, isNotNull, reason: 'unplayed bars carry an outline');
  for (final neon in p.played) {
    expect(contrast(p.unplayed, neon), greaterThanOrEqualTo(3.0),
        reason: 'unplayed body vs played $neon');
  }
  for (final bg in backgrounds) {
    expect(contrast(edge!, bg), greaterThanOrEqualTo(3.0),
        reason: 'unplayed outline vs background $bg');
  }
  expect(contrast(edge!, p.unplayed), greaterThanOrEqualTo(3.0),
      reason: 'outline vs body');
}

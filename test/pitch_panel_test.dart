import 'package:echomic/pitch.dart';
import 'package:echomic/pitch_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('pitchGraphSegments', () {
    const size = Size(99, 72);

    test('null sample splits the line; newest sample sits at the right edge',
        () {
      final segs = pitchGraphSegments([60, 62, null, 64, 64], 100, size);
      expect(segs.length, 2);
      expect(segs[0].length, 2);
      expect(segs[1].length, 2);
      expect(segs.last.last.dx, closeTo(size.width, 1e-9));
      expect(segs.first.first.dx, closeTo(size.width - 4, 1e-9));
    });

    test('centred on the median, span is +-12 semitones, higher note is higher',
        () {
      final segs = pitchGraphSegments([60, 62, 64], 3, size);
      final pts = segs.single;
      expect(pts[1].dy, closeTo(size.height / 2, 1e-9)); // median 62
      expect(pts[2].dy, lessThan(pts[1].dy));
      expect(pts[0].dy, greaterThan(pts[1].dy));
      final far = pitchGraphSegments([60, 60, 100], 3, size).single;
      expect(far.last.dy, 0); // clamped to the top edge
    });

    test('no voiced sample gives no segments', () {
      expect(pitchGraphSegments([null, null], 100, size), isEmpty);
      expect(pitchGraphCenter(const [null]), isNull);
      expect(pitchGraphCenter([60, 70, 62]), 62);
    });
  });

  group('PitchPanel', () {
    late ValueNotifier<double?> current;
    late ValueNotifier<int> tick;
    late PitchHistory history;

    setUp(() {
      current = ValueNotifier(null);
      tick = ValueNotifier(0);
      history = PitchHistory(100);
    });

    tearDown(() {
      current.dispose();
      tick.dispose();
    });

    Future<void> pump(WidgetTester tester) => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: PitchPanel(current: current, history: history, tick: tick),
          ),
        ));

    String text(WidgetTester tester, String key) =>
        tester.widget<Text>(find.byKey(Key(key))).data!;

    testWidgets('shows a dash while nothing is sung', (tester) async {
      await pump(tester);
      expect(text(tester, 'pitchKorean'), '–');
      expect(text(tester, 'pitchLetter').trim(), isEmpty);
    });

    testWidgets('has a title, and an idle hint that goes while a note is sung',
        (tester) async {
      await pump(tester);
      expect(find.text('음정'), findsOneWidget);
      expect(find.text('노래하면 음이 표시돼요'), findsOneWidget);
      current.value = 69;
      await tester.pump();
      expect(find.text('음정'), findsOneWidget);
      expect(find.text('노래하면 음이 표시돼요'), findsNothing);
    });

    testWidgets('the idle hint does not come back on silent frames',
        (tester) async {
      await pump(tester);
      expect(find.text('노래하면 음이 표시돼요'), findsOneWidget);
      current.value = 69;
      await tester.pump();
      current.value = null; // a pause between phrases
      await tester.pump();
      expect(find.text('노래하면 음이 표시돼요'), findsNothing);
      current.value = 60;
      await tester.pump();
      current.value = null;
      await tester.pump();
      expect(find.text('노래하면 음이 표시돼요'), findsNothing);
      expect(text(tester, 'pitchKorean'), '–', reason: 'the note itself does');
    });

    testWidgets('a panel built while a note is sung shows no hint',
        (tester) async {
      current.value = 69;
      await pump(tester);
      expect(find.text('노래하면 음이 표시돼요'), findsNothing);
    });

    testWidgets('shows 도레미 name and letter and follows the notifier',
        (tester) async {
      await pump(tester);
      current.value = 69.1; // A4
      await tester.pump();
      expect(text(tester, 'pitchKorean'), '라');
      expect(text(tester, 'pitchLetter'), 'A4');

      current.value = 60; // C4
      await tester.pump();
      expect(text(tester, 'pitchKorean'), '도');
      expect(text(tester, 'pitchLetter'), 'C4');

      current.value = 66.4; // F#4
      await tester.pump();
      expect(text(tester, 'pitchKorean'), '파#');
      expect(text(tester, 'pitchLetter'), 'F#4');

      current.value = null;
      await tester.pump();
      expect(text(tester, 'pitchKorean'), '–');
    });

    testWidgets('graph repaints when the tick fires', (tester) async {
      await pump(tester);
      final paint =
          tester.renderObject<RenderBox>(find.byKey(const Key('pitchGraph')));
      expect(paint.debugNeedsPaint, isFalse);
      history.add(60);
      tick.value++;
      expect(paint.debugNeedsPaint, isTrue);
      await tester.pump();
      expect(paint.debugNeedsPaint, isFalse);
    });

    testWidgets('graph draws a path only for voiced history', (tester) async {
      await pump(tester);
      final finder = find.byKey(const Key('pitchGraph'));
      expect(
          tester.renderObject(finder), paintsExactlyCountTimes(#drawPath, 0));
      history
        ..add(60)
        ..add(62)
        ..add(64);
      tick.value++;
      await tester.pump();
      expect(
          tester.renderObject(finder), paintsExactlyCountTimes(#drawPath, 1));
    });
  });
}

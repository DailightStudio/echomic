import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:echomic/ui_kit.dart';

void main() {
  testWidgets('MockupImage shows the fallback when the asset is missing',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: MockupImage(
        name: 'missing.webp',
        width: 40,
        height: 30,
        fallback: SizedBox(key: Key('fb')),
      ),
    ));
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    expect(find.byKey(const Key('fb')), findsOneWidget);
  });
}

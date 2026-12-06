import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pendant_lifelog/ui/pendant_guide_screen.dart';

void main() {
  testWidgets('the pendant guide lays out on a phone screen and scrolls to its end', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MaterialApp(home: PendantGuideScreen()));
    expect(find.text('Návod k pendantu'), findsOneWidget);
    expect(find.text('Krátký stisk'), findsOneWidget);

    await tester.scrollUntilVisible(find.text('Zdroje'), 400);
    expect(find.text('Zdroje'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

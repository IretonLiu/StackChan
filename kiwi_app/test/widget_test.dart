import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/main.dart';

void main() {
  testWidgets('pet is the home focal point and model is a safe preview', (
    tester,
  ) async {
    await tester.pumpWidget(const KiwiApp());
    expect(find.text('YOUR PET'), findsOneWidget);
    expect(find.text('STATUS UNKNOWN'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('FIND STACKCHAN'), findsOneWidget);
    await tester.tap(find.text('MODEL'));
    await tester.pump();
    expect(find.text('MODEL ACTIVITY'), findsOneWidget);
    expect(find.text('NO LIVE SIGNAL'), findsOneWidget);
    expect(
      find.textContaining('does not show live model or microphone activity'),
      findsOneWidget,
    );
    expect(find.text('PHONE BACKEND  /  EXPERIMENTAL'), findsOneWidget);
    expect(find.text('Stopped'), findsOneWidget);
    expect(find.text('CONNECT SERVER'), findsNothing);
    await tester.tap(find.text('HOME'));
    await tester.pump();
    expect(find.text('YOUR PET'), findsOneWidget);
  });

  testWidgets('small screen stays usable', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const KiwiApp());
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('MODEL'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('large text does not overflow on a small screen', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(1.5)),
          child: CompanionShell(),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('MODEL'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('model preview works with reduced motion', (tester) async {
    await tester.pumpWidget(
      const MediaQuery(
        data: MediaQueryData(disableAnimations: true),
        child: KiwiApp(),
      ),
    );
    await tester.tap(find.text('MODEL'));
    await tester.pump();
    expect(find.byType(MatrixPreview), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/main.dart';
import 'package:kiwi_companion/pet_hero.dart';

Future<void> openMenu(WidgetTester tester) async {
  await tester.tap(find.text('MENU'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('hero is the stage and controls appear only in the menu', (
    tester,
  ) async {
    await tester.pumpWidget(const KiwiApp());
    expect(find.text('KIWI  //  COMPANION'), findsOneWidget);
    expect(find.text('OFFLINE'), findsOneWidget);
    expect(find.byType(PetHero), findsOneWidget);
    expect(find.text('HAPPY FACE'), findsNothing);
    expect(find.text('MODEL'), findsNothing);
    await openMenu(tester);
    expect(find.text('INTERACT'), findsOneWidget);
    expect(find.text('PET STATE'), findsOneWidget);
    expect(find.text('MODEL'), findsOneWidget);
    expect(find.text('SETTINGS'), findsOneWidget);
    expect(find.byType(PetHero), findsOneWidget);
    await tester.tap(find.text('MODEL'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('01  /  CURRENT ACTIVITY'), findsOneWidget);
    expect(find.text('Phone host stopped'), findsOneWidget);
    expect(find.textContaining('Decorative matrix'), findsOneWidget);
    expect(find.text('SPEECH RECOGNITION'), findsOneWidget);
    expect(find.text('PHONE BACKEND  /  EXPERIMENTAL'), findsNothing);
    await tester.tap(find.text('‹  KIWI'));
    await tester.pump();
    expect(find.byType(PetHero), findsOneWidget);
  });

  testWidgets(
    'interaction and pet-state menus do not pretend an offline pet is available',
    (tester) async {
      await tester.pumpWidget(const KiwiApp());
      await openMenu(tester);
      await tester.tap(find.text('INTERACT'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('HAPPY FACE'), findsOneWidget);
      expect(
        find.textContaining('Available when Kiwi is connected'),
        findsOneWidget,
      );
      final tile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'HAPPY FACE'),
      );
      expect(tile.onTap, isNull);
      await tester.tap(find.text('CLOSE  [ × ]'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await openMenu(tester);
      await tester.tap(find.text('PET STATE'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('No state report available.'), findsOneWidget);
      expect(find.text('Not connected'), findsOneWidget);
    },
  );

  testWidgets('small screen and larger text keep menu usable', (tester) async {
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
    await openMenu(tester);
    expect(find.text('INTERACT'), findsOneWidget);
    expect(find.text('MODEL'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('MODEL'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
  });

  testWidgets('model preview works with reduced motion', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: Size(800, 600), disableAnimations: true),
          child: CompanionShell(),
        ),
      ),
    );
    await openMenu(tester);
    await tester.tap(find.text('MODEL'));
    await tester.pump();
    expect(find.byType(MatrixPreview), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_hero.dart';

void main() {
  testWidgets('only connected hero accepts touches', (tester) async {
    var taps = 0;
    Widget build(bool connected) => MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 320,
            child: PetHero(connected: connected, onTap: () => taps++),
          ),
        ),
      ),
    );
    await tester.pumpWidget(build(false));
    await tester.tap(find.byType(PetHero));
    expect(taps, 0);
    await tester.pumpWidget(build(true));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byType(PetHero));
    expect(taps, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(build(false));
    await tester.tap(find.byType(PetHero));
    expect(taps, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('entrance completes, interrupts on disconnect and can replay', (
    tester,
  ) async {
    Widget build(bool connected) => MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 320,
            child: PetHero(connected: connected, onTap: () {}),
          ),
        ),
      ),
    );
    final sign = find.byKey(const ValueKey('kiwi-hero-404-sign'));
    final face = find.byKey(const ValueKey('kiwi-hero-face'));
    await tester.pumpWidget(build(false));
    expect(sign, findsOneWidget);
    expect(face, findsNothing);
    await tester.pumpWidget(build(true));
    await tester.pump(const Duration(milliseconds: 300));
    expect(face, findsOneWidget);
    expect(sign, findsOneWidget);
    await tester.pumpWidget(build(false));
    expect(sign, findsOneWidget);
    expect(face, findsNothing);
    await tester.pumpWidget(build(true));
    await tester.pump(const Duration(milliseconds: 400));
    expect(sign, findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(sign, findsNothing);
    expect(face, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('already connected starts settled with no sign', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PetHero(connected: true, onTap: () {})),
      ),
    );
    expect(find.byKey(const ValueKey('kiwi-hero-face')), findsOneWidget);
    expect(find.byKey(const ValueKey('kiwi-hero-404-sign')), findsNothing);
  });

  testWidgets('connection changes work with reduced motion', (tester) async {
    Widget build(bool connected) => MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Scaffold(
          body: PetHero(connected: connected, onTap: () {}),
        ),
      ),
    );
    await tester.pumpWidget(build(false));
    await tester.pumpWidget(build(true));
    await tester.pump();
    expect(find.byKey(const ValueKey('kiwi-hero-face')), findsOneWidget);
    expect(find.byKey(const ValueKey('kiwi-hero-404-sign')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(build(false));
    expect(tester.takeException(), isNull);
  });
}

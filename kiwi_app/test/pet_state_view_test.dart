import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/backend_service.dart';
import 'package:kiwi_companion/pet_state_view.dart';

class FakeStatus implements PhoneBackendStatus {
  FakeStatus({
    this.petConnected = true,
    this.deviceState = 'unknown',
    this.stateReceivedAt,
  });
  @override
  final bool petConnected;
  @override
  final String deviceState;
  @override
  final DateTime? stateReceivedAt;
  @override
  bool get running => true;
  @override
  bool get busy => false;
  @override
  String? get error => null;
  @override
  String get activity => 'idle';
  @override
  int? get port => 8443;
}

void main() {
  Future<void> show(WidgetTester tester, PhoneBackendStatus? status) =>
      tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PetStateView(backend: status)),
        ),
      );

  testWidgets('no report is unknown, even if a stale name is supplied', (
    tester,
  ) async {
    await show(tester, FakeStatus(deviceState: 'sleeping'));
    expect(find.text('Unknown'), findsOneWidget);
    expect(find.text('Sleeping'), findsNothing);
    expect(find.text('Waiting for a state report from Kiwi.'), findsOneWidget);
    await show(tester, null);
    expect(find.text('No state report available.'), findsOneWidget);
  });

  for (final state in ['awake', 'sleeping', 'waking']) {
    testWidgets('$state is a timestamped report, not a live heartbeat', (
      tester,
    ) async {
      await show(
        tester,
        FakeStatus(
          deviceState: state,
          stateReceivedAt: DateTime(2020, 1, 1, 12),
        ),
      );
      expect(
        find.text('${state[0].toUpperCase()}${state.substring(1)}'),
        findsOneWidget,
      );
      expect(find.textContaining('Last reported 2020-01-01'), findsOneWidget);
    });
  }

  testWidgets('disconnected report is labelled last known', (tester) async {
    await show(
      tester,
      FakeStatus(
        petConnected: false,
        deviceState: 'awake',
        stateReceivedAt: DateTime(2020, 1, 1, 12),
      ),
    );
    expect(find.text('Awake'), findsOneWidget);
    expect(find.textContaining('Last known report'), findsOneWidget);
    expect(find.textContaining('Kiwi disconnected'), findsOneWidget);
  });
}

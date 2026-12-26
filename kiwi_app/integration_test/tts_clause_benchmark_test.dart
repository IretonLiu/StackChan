import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/kokoro_clause_benchmark.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const root = String.fromEnvironment('KIWI_TTS_BENCHMARK_ROOT');
  testWidgets(
    'compare warmed clause and unsplit Kokoro on Android',
    (tester) async {
      expect(Platform.isAndroid, isTrue);
      await benchmarkKokoroClauses(root);
    },
    skip: root.isEmpty,
    timeout: const Timeout(Duration(minutes: 6)),
  );
}

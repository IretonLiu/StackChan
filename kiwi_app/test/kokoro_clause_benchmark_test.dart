import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/kokoro_clause_benchmark.dart';

void main() {
  final root = Platform.environment['KIWI_TEST_TTS_INT8_MODEL'];
  test(
    'compare bounded Kokoro clause callbacks using synthetic text',
    () => benchmarkKokoroClauses(root!),
    skip: root == null,
    timeout: const Timeout(Duration(minutes: 6)),
  );
}

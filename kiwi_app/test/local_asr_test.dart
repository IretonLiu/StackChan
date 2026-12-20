import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_asr.dart';

void main() {
  test(
    'rejects invalid and unbounded PCM without invoking native code',
    () async {
      var calls = 0;
      final asr = LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async {
          calls++;
          return 'hello';
        },
      );
      await expectLater(asr.transcribe(Uint8List(0)), throwsArgumentError);
      await expectLater(asr.transcribe(Uint8List(3)), throwsArgumentError);
      await expectLater(
        asr.transcribe(Uint8List(LocalAsr.maxPcmBytes + 2)),
        throwsArgumentError,
      );
      expect(calls, 0);
      asr.close();
    },
  );

  test(
    'cancellation discards late results and keeps the admission slot busy',
    () async {
      final pendingNative = Completer<String>();
      Uint8List? supplied;
      final asr = LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, pcm, _) {
          supplied = pcm;
          return pendingNative.future;
        },
      );
      final input = Uint8List.fromList([1, 2]);
      final pending = asr.transcribe(input);
      input[0] = 99;
      expect(supplied![0], 1);
      asr.cancel();
      await expectLater(asr.transcribe(Uint8List(2)), throwsStateError);
      pendingNative.complete('late partial result');
      await expectLater(pending, throwsA(isA<AsrCancelled>()));
      expect(asr.busy, isFalse);
      asr.close();
    },
  );

  test('fails closed if model files are missing', () async {
    final dir = await Directory.systemTemp.createTemp('kiwi-asr-test-');
    try {
      final asr = LocalAsr(modelDirectory: dir.path);
      await expectLater(asr.prepare(), throwsFormatException);
      await expectLater(asr.transcribe(Uint8List(2)), throwsFormatException);
      asr.close();
    } finally {
      await dir.delete();
    }
  });

  test(
    'can transcribe an explicitly staged public test sample',
    () async {
      final model = Platform.environment['KIWI_TEST_ASR_MODEL']!;
      final sample = Platform.environment['KIWI_TEST_ASR_PCM']!;
      final pcm = await File(sample).readAsBytes();
      final asr = LocalAsr(modelDirectory: model);
      await asr.prepare();
      await asr.prepare(); // idempotent
      final transcript = await asr.transcribe(pcm);
      expect(transcript.toLowerCase(), contains('nightfall'));
      asr.close();
    },
    skip:
        Platform.environment['KIWI_TEST_ASR_MODEL'] == null ||
        Platform.environment['KIWI_TEST_ASR_PCM'] == null,
  );
}

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_vad.dart';

void main() {
  test('rejects absent and unverified models before native loading', () async {
    final dir = await Directory.systemTemp.createTemp('kiwi-vad-test-');
    try {
      final model = File('${dir.path}/fake.onnx');
      await model.writeAsBytes([1, 2, 3]);
      await expectLater(
        LocalVad.start(modelPath: model.path, expectedSha256: 'x' * 64),
        throwsFormatException,
      );
      await expectLater(
        LocalVad.start(modelPath: model.path, expectedSha256: '0' * 64),
        throwsFormatException,
      );
      await expectLater(
        LocalVad.start(
          modelPath: '${dir.path}/missing',
          expectedSha256: '0' * 64,
        ),
        throwsFormatException,
      );
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test(
    'segments an explicitly staged public sample',
    () async {
      final model = Platform.environment['KIWI_TEST_VAD_MODEL']!;
      final sample = Platform.environment['KIWI_TEST_ASR_PCM']!;
      final vad = await LocalVad.start(
        modelPath: model,
        expectedSha256:
            '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
      );
      try {
        await expectLater(vad.addFrame(Uint8List(3)), throwsFormatException);
        final pcm = await File(sample).readAsBytes();
        var detected = false;
        var completed = 0;
        for (var offset = 0; offset < pcm.length + 32000; offset += 1920) {
          final frame = Uint8List(1920);
          if (offset < pcm.length) {
            final end = offset + 1920 < pcm.length ? offset + 1920 : pcm.length;
            frame.setRange(0, end - offset, pcm.sublist(offset, end));
          }
          final result = await vad.addFrame(frame);
          detected |= result.speechDetected;
          if (result.completedPcm != null) {
            completed++;
            expect(result.completedPcm!.length, lessThanOrEqualTo(480000));
            expect(result.completedPcm!.length.isEven, isTrue);
          }
        }
        expect(detected, isTrue);
        expect(completed, greaterThanOrEqualTo(1));
      } finally {
        await vad.close();
      }
    },
    skip:
        Platform.environment['KIWI_TEST_VAD_MODEL'] == null ||
        Platform.environment['KIWI_TEST_ASR_PCM'] == null,
  );
}

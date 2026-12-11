import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/vad_pcm_buffer.dart';

void main() {
  Uint8List frame(int value) =>
      Uint8List(VadPcmBuffer.frameBytes)
        ..fillRange(0, VadPcmBuffer.frameBytes, value);

  test(
    'keeps onset preroll and speech in chronological order without duplication',
    () {
      final buffer = VadPcmBuffer();
      expect(buffer.add(frame(1), detected: false, completed: false), isNull);
      expect(buffer.add(frame(2), detected: false, completed: false), isNull);
      expect(buffer.add(frame(3), detected: true, completed: false), isNull);
      expect(buffer.add(frame(4), detected: true, completed: false), isNull);
      final result = buffer.add(frame(5), detected: false, completed: true)!;
      expect(result.length, 5 * VadPcmBuffer.frameBytes);
      expect(
        [for (var i = 0; i < 5; i++) result[i * VadPcmBuffer.frameBytes]],
        [1, 2, 3, 4, 5],
      );
    },
  );

  test('bounds preroll and rejects completion without onset', () {
    final buffer = VadPcmBuffer();
    for (var i = 0; i < 20; i++) {
      buffer.add(frame(i), detected: false, completed: false);
    }
    expect(
      () => buffer.add(frame(20), detected: false, completed: true),
      throwsFormatException,
    );
    final next = VadPcmBuffer();
    for (var i = 0; i < 20; i++) {
      next.add(frame(i), detected: false, completed: false);
    }
    next.add(frame(20), detected: true, completed: false);
    final result = next.add(frame(21), detected: false, completed: true)!;
    expect(result.length, 18 * VadPcmBuffer.frameBytes);
    expect(result.first, 4);
  });
}

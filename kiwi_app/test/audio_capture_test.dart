import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/audio_capture.dart';

void main() {
  test('captures only complete PCM frames and invalidates completed turns', () {
    final capture = PetAudioCapture();
    final generation = capture.start();
    final frame = Uint8List(PetAudioCapture.frameBytes)..[0] = 17;
    capture.add(generation, frame);
    frame[0] = 19; // The capture must not retain caller-owned mutable buffers.
    final audio = capture.finish(generation);
    expect(audio.length, PetAudioCapture.frameBytes);
    expect(audio[0], 17);
    expect(capture.active, isFalse);
    expect(() => capture.finish(generation), throwsStateError);
  });

  test('rejects empty turns', () {
    final capture = PetAudioCapture();
    final generation = capture.start();
    expect(() => capture.finish(generation), throwsFormatException);
    expect(capture.active, isFalse);
  });

  test('rejects malformed frames and invalidates the generation', () {
    final capture = PetAudioCapture();
    final generation = capture.start();
    expect(() => capture.add(generation, Uint8List(3)), throwsFormatException);
    expect(capture.active, isFalse);
    expect(() => capture.finish(generation), throwsStateError);
  });

  test('capture memory is bounded and excess discards the turn', () {
    final capture = PetAudioCapture();
    final generation = capture.start();
    final frame = Uint8List(PetAudioCapture.frameBytes);
    for (var i = 0; i < PetAudioCapture.maxFrames; i++) {
      capture.add(generation, frame);
    }
    expect(capture.frameCount, PetAudioCapture.maxFrames);
    expect(() => capture.add(generation, frame), throwsFormatException);
    expect(capture.active, isFalse);
    expect(() => capture.finish(generation), throwsStateError);
  });

  test('cancel and replacement reject stale asynchronous input', () {
    final capture = PetAudioCapture();
    final first = capture.start();
    capture.cancel();
    final second = capture.start();
    expect(
      () => capture.add(first, Uint8List(PetAudioCapture.frameBytes)),
      throwsStateError,
    );
    expect(capture.active, isTrue);
    capture.add(second, Uint8List(PetAudioCapture.frameBytes));
    expect(capture.finish(second).length, PetAudioCapture.frameBytes);
  });
}

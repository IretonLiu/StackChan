import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/speech_delivery.dart';

void main() {
  test('PCM pacing compensates per-frame scheduling overhead', () {
    final pacer = SpeechPacer();
    expect(pacer.delayAfterFrameMicros(960, 0), 20000);
    expect(pacer.delayAfterFrameMicros(960, 21000), 19000);
    expect(pacer.delayAfterFrameMicros(960, 41000), 19000);
    // 80 bytes represent 1.667 ms, not a whole 20 ms frame.
    expect(pacer.delayAfterFrameMicros(80, 60000), 1666);
  });

  test('PCM pacing bounds catch-up after a large stall', () {
    final pacer = SpeechPacer();
    expect(pacer.delayAfterFrameMicros(960, 0), 20000);
    expect(pacer.delayAfterFrameMicros(960, 500000), 0);
    expect(pacer.delayAfterFrameMicros(960, 500000), 0);
    expect(pacer.delayAfterFrameMicros(960, 500000), 0);
    expect(pacer.delayAfterFrameMicros(960, 500000), 0);
    expect(pacer.delayAfterFrameMicros(960, 500000), 20000);
    expect(() => pacer.delayAfterFrameMicros(3, 500000), throwsArgumentError);
  });

  test('requires capture stop and readiness before any speaker frame', () {
    final speech = SpeechDelivery(id: 'abcd', pcm: Uint8List(2000));
    expect(() => speech.nextFrame(), throwsStateError);
    expect(() => speech.ready('abcd'), throwsStateError);
    expect(speech.endCapture(), {'type': 'session.end', 'reason': 'speech'});
    expect(() => speech.nextFrame(), throwsStateError);
    expect(speech.captureStopped(), {
      'type': 'speech.prepare',
      'id': 'abcd',
      'samples': 1000,
      'sample_rate': 24000,
    });
    expect(() => speech.ready('ffff'), throwsStateError);
    speech.ready('abcd');
    expect(() => speech.end(), throwsStateError);
    expect(speech.nextFrame()!.length, 960);
    expect(speech.nextFrame()!.length, 960);
    expect(speech.nextFrame()!.length, 80);
    expect(speech.nextFrame(), isNull);
    expect(speech.end(), {'type': 'speech.end', 'id': 'abcd'});
    expect(() => speech.done('ffff', 'completed'), throwsStateError);
    speech.done('abcd', 'completed');
    expect(speech.phase, SpeechPhase.finished);
    expect(speech.cancel(), isNull);
  });

  test('busy, invalid and cancelled sessions never start output', () {
    expect(
      () => SpeechDelivery(id: 'A', pcm: Uint8List(2)),
      throwsArgumentError,
    );
    expect(
      () => SpeechDelivery(id: 'a', pcm: Uint8List(0)),
      throwsArgumentError,
    );
    expect(
      () => SpeechDelivery(id: 'a', pcm: Uint8List(3)),
      throwsArgumentError,
    );
    expect(
      () =>
          SpeechDelivery(id: 'a', pcm: Uint8List(SpeechDelivery.maxBytes + 2)),
      throwsArgumentError,
    );
    final busy = SpeechDelivery(id: 'a', pcm: Uint8List(2));
    busy.endCapture();
    busy.captureStopped();
    busy.done('a', 'busy');
    expect(() => busy.nextFrame(), throwsStateError);
    final canceled = SpeechDelivery(id: 'b', pcm: Uint8List(2));
    canceled.endCapture();
    canceled.captureStopped();
    expect(canceled.cancel(), {'type': 'speech.cancel', 'id': 'b'});
    expect(() => canceled.ready('b'), throwsStateError);
    expect(() => canceled.done('b', 'completed'), throwsStateError);
  });

  test('cancel before prepare never emits a speech cancel or audio', () {
    final speech = SpeechDelivery(id: 'c', pcm: Uint8List(2));
    speech.endCapture();
    expect(speech.cancel(), isNull);
    expect(() => speech.captureStopped(), throwsStateError);
    expect(() => speech.nextFrame(), throwsStateError);
  });
}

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

  test('experimental lead wait preserves a bounded speaker cushion', () {
    final guard = SpeechStreamLeadGuard();
    // 200 ms is queued at the moment prefill is sent. Leave 40 ms of
    // estimated lead and recheck every 20 ms at most.
    expect(guard.waitMicros(samplesSent: 4800, elapsedMicros: 0), 20000);
    expect(guard.waitMicros(samplesSent: 4800, elapsedMicros: 150000), 10000);
    expect(guard.waitMicros(samplesSent: 4800, elapsedMicros: 160000), 0);
    expect(guard.waitMicros(samplesSent: 4800, elapsedMicros: 250000), 0);
    expect(
      () => guard.waitMicros(samplesSent: -1, elapsedMicros: 0),
      throwsArgumentError,
    );
    expect(
      () => guard.waitMicros(samplesSent: 0, elapsedMicros: -1),
      throwsArgumentError,
    );
  });

  test('stream buffer packs chunks and pads a short boundary frame', () {
    final buffer = SpeechStreamBuffer();
    buffer.add(Uint8List.fromList([1, 2, 3, 4]));
    final frame = buffer.nextFrame()!;
    expect(frame.pcm.length, 960);
    expect(frame.pcm.sublist(0, 4), [1, 2, 3, 4]);
    expect(frame.pcm.sublist(4).every((byte) => byte == 0), isTrue);
    expect(frame.paddingBytes, 956);
    expect(buffer.hasAudio, isFalse);
    buffer.finish();
    expect(buffer.nextFrame(), isNull);
  });

  test('stream buffer keeps queued audio bounded and exact at end', () {
    final buffer = SpeechStreamBuffer();
    final audio = Uint8List.fromList(List.generate(1000, (i) => i % 256));
    buffer.add(audio);
    final first = buffer.nextFrame()!;
    expect(first.pcm.sublist(0, 960), audio.sublist(0, 960));
    buffer.finish();
    final last = buffer.nextFrame()!;
    expect(last.pcm, audio.sublist(960));
    expect(last.paddingBytes, 0);
    expect(buffer.nextFrame(), isNull);
    expect(() => buffer.add(Uint8List(2)), throwsFormatException);
  });

  test('stream buffer rejects a malformed chunk or excess event count', () {
    final buffer = SpeechStreamBuffer();
    expect(() => buffer.add(Uint8List(0)), throwsFormatException);
    expect(() => buffer.add(Uint8List(3)), throwsFormatException);
    final full = SpeechStreamBuffer();
    for (var i = 0; i < SpeechStreamDelivery.maxChunks; i++) {
      full.add(Uint8List(960));
    }
    expect(() => full.add(Uint8List(2)), throwsFormatException);
  });

  test('gap guard allows bounded silence and resets on audio', () {
    final gap = SpeechStreamGapGuard(maxSilenceMicros: 40000);
    expect(gap.addSilence(20000), isTrue);
    expect(gap.addSilence(20000), isTrue);
    expect(gap.addSilence(1), isFalse);
    expect(gap.silenceMicros, 40000);
    gap.addAudio();
    expect(gap.silenceMicros, 0);
    expect(gap.addSilence(20000), isTrue);
    expect(
      () => SpeechStreamGapGuard(maxSilenceMicros: 0),
      throwsArgumentError,
    );
  });

  test('streaming requires readiness and exact bounded final count', () {
    final stream = SpeechStreamDelivery(id: 'abcd', maxSamples: 1000);
    expect(() => stream.recordFrame(Uint8List(960)), throwsStateError);
    expect(stream.endCapture(), {'type': 'session.end', 'reason': 'speech'});
    expect(stream.captureStopped(), {
      'type': 'speech.stream.prepare',
      'id': 'abcd',
      'max_samples': 1000,
      'sample_rate': 24000,
    });
    expect(() => stream.ready('bad'), throwsStateError);
    stream.ready('abcd');
    expect(() => stream.end(), throwsStateError);
    stream.recordFrame(Uint8List(960));
    stream.recordFrame(Uint8List(960));
    stream.recordFrame(Uint8List(80));
    expect(stream.samples, 1000);
    expect(() => stream.recordFrame(Uint8List(2)), throwsArgumentError);
    expect(stream.end(), {
      'type': 'speech.stream.end',
      'id': 'abcd',
      'samples': 1000,
    });
    expect(() => stream.done('bad', 'completed'), throwsStateError);
    stream.done('abcd', 'completed');
    expect(stream.phase, SpeechPhase.finished);
  });

  test('streaming rejects malformed frames, overflow and post-tail input', () {
    expect(() => SpeechStreamDelivery(id: 'BAD'), throwsArgumentError);
    expect(
      () => SpeechStreamDelivery(id: 'a', maxSamples: 0),
      throwsArgumentError,
    );
    expect(
      () => SpeechStreamDelivery(id: 'a', maxSamples: 1440001),
      throwsArgumentError,
    );
    final stream = SpeechStreamDelivery(id: 'b', maxSamples: 500);
    stream.endCapture();
    stream.captureStopped();
    stream.ready('b');
    expect(() => stream.recordFrame(Uint8List(0)), throwsArgumentError);
    expect(() => stream.recordFrame(Uint8List(3)), throwsArgumentError);
    expect(() => stream.recordFrame(Uint8List(962)), throwsArgumentError);
    stream.recordFrame(Uint8List(960));
    expect(() => stream.recordFrame(Uint8List(42)), throwsArgumentError);
    stream.recordFrame(Uint8List(40));
    expect(() => stream.recordFrame(Uint8List(2)), throwsArgumentError);
    expect(stream.cancel(), {'type': 'speech.cancel', 'id': 'b'});
    expect(() => stream.end(), throwsStateError);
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

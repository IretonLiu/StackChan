import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';

// Run with the same Android debug signing configuration as the installed
// app; a different signature makes Android uninstall the app and delete
// app files/Keystore-protected settings. Fixed synthetic text only.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const root = String.fromEnvironment('KIWI_POCKET_DEVICE_ROOT');
  testWidgets(
    'Pocket TTS streams and cancels through the Kiwi Android bridge',
    (tester) async {
      expect(Platform.isAndroid, isTrue);
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        pocketModelDirectory: root,
        robotStrength: 0,
        speechGain: 1.5,
        softLimit: true,
        pitchSemitones: 2,
        speed: 1.02,
      );
      try {
        final prepareClock = Stopwatch()..start();
        await tts.prepare();
        debugPrint(
          'POCKET_PHONE prepare_ms=${prepareClock.elapsedMilliseconds}',
        );
        expect(tts.usesPocket, isTrue);
        final clock = Stopwatch()..start();
        var first = -1, count = 0, bytes = 0;
        await for (final chunk in tts.synthesizePcmTextStream(
          Future.value('Hello there, how can I help?'),
        )) {
          if (first < 0) first = clock.elapsedMilliseconds;
          count++;
          bytes += chunk.length;
        }
        debugPrint(
          'POCKET_PHONE first_ms=$first total_ms=${clock.elapsedMilliseconds} '
          'audio_ms=${bytes * 1000 ~/ 48000} chunks=$count bytes=$bytes',
        );
        expect(first, greaterThanOrEqualTo(0));
        expect(first, lessThan(5000));
        expect(count, greaterThanOrEqualTo(1));
        expect(bytes, greaterThan(0));
        expect(bytes, lessThanOrEqualTo(LocalTts.maxSamples * 2));
        expect(tts.busy, isFalse);

        final cancelClock = Stopwatch()..start();
        final firstChunk = Completer<int>();
        var chunks = 0;
        final subscription = tts
            .synthesizePcmTextStream(
              Future.value(
                'This is a longer sentence that should be cancelled while '
                'it is still generating so the bridge stops early.',
              ),
            )
            .listen(
              (_) {
                chunks++;
                if (!firstChunk.isCompleted) {
                  firstChunk.complete(cancelClock.elapsedMilliseconds);
                }
              },
              onError: (Object error) =>
                  debugPrint('POCKET_CANCEL error=$error'),
            );
        final firstMs = await firstChunk.future.timeout(
          const Duration(seconds: 8),
        );
        tts.cancel();
        final cancelWait = Stopwatch()..start();
        for (var i = 0; i < 200 && tts.busy; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(tts.busy, isFalse);
        debugPrint(
          'POCKET_CANCEL first_ms=$firstMs chunks=$chunks '
          'clear_ms=${cancelWait.elapsedMilliseconds}',
        );
        await subscription.cancel();

        final longClock = Stopwatch()..start();
        var longFirst = -1, longChunks = 0, longBytes = 0;
        await for (final chunk in tts.synthesizePcmTextStream(
          Future.value(
            'Sometimes it is better to pause, take a breath, and enjoy the '
            'quiet moments around us.',
          ),
        )) {
          if (longFirst < 0) longFirst = longClock.elapsedMilliseconds;
          longChunks++;
          longBytes += chunk.length;
        }
        debugPrint(
          'POCKET_PHONE_LONG first_ms=$longFirst '
          'total_ms=${longClock.elapsedMilliseconds} '
          'audio_ms=${longBytes * 1000 ~/ 48000} chunks=$longChunks',
        );
        expect(longFirst, greaterThanOrEqualTo(0));
        expect(longFirst, lessThan(5000));
        expect(longBytes, greaterThan(0));
        expect(tts.busy, isFalse);

        // More than 32 prompt tokens exercises chunked batched prefill.
        final chunkedClock = Stopwatch()..start();
        var chunkedFirst = -1, chunkedChunks = 0, chunkedBytes = 0;
        await for (final chunk in tts.synthesizePcmTextStream(
          Future.value(
            'When the morning light comes through the window, I like to make '
            'a warm cup of tea, sit quietly for a little while, and think '
            'about all the small things that make the day feel calm and gentle.',
          ),
        )) {
          if (chunkedFirst < 0) chunkedFirst = chunkedClock.elapsedMilliseconds;
          chunkedChunks++;
          chunkedBytes += chunk.length;
        }
        debugPrint(
          'POCKET_PHONE_CHUNKED first_ms=$chunkedFirst '
          'total_ms=${chunkedClock.elapsedMilliseconds} '
          'audio_ms=${chunkedBytes * 1000 ~/ 48000} chunks=$chunkedChunks',
        );
        expect(chunkedFirst, greaterThanOrEqualTo(0));
        expect(chunkedFirst, lessThan(5000));
        expect(chunkedBytes, greaterThan(0));
        expect(tts.busy, isFalse);
      } finally {
        tts.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

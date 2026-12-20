import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/whisper_shadow.dart';

void main() {
  test(
    'missing model fails closed and does not repeat worker initialization',
    () async {
      final dir = await Directory.systemTemp.createTemp('kiwi-whisper-test-');
      final shadow = WhisperShadow(dir.path);
      try {
        await expectLater(
          shadow.compare(Uint8List(1920)),
          throwsFormatException,
        );
        expect(await shadow.compare(Uint8List(1920)), isNull);
      } finally {
        shadow.close();
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'loaded worker survives removed model files; a new worker rejects them',
    () async {
      final source = Directory(
        Platform.environment['KIWI_TEST_WHISPER_MODEL']!,
      );
      final temp = await Directory.systemTemp.createTemp(
        'kiwi-whisper-loaded-',
      );
      final pcm = await File(Platform.environment['KIWI_TEST_ASR_PCM']!)
          .readAsBytes();
      for (final name in WhisperShadow.hashes.keys) {
        await File('${source.path}/$name').copy('${temp.path}/$name');
      }
      final loaded = WhisperShadow(temp.path);
      final fresh = WhisperShadow(temp.path);
      try {
        await loaded.prepare();
        for (final name in WhisperShadow.hashes.keys) {
          await File('${temp.path}/$name').delete();
        }
        final result = await loaded.compare(pcm);
        expect(result!.toLowerCase(), contains('nightfall'));
        await expectLater(fresh.prepare(), throwsFormatException);
      } finally {
        loaded.close();
        fresh.close();
        await temp.delete(recursive: true);
      }
    },
    skip:
        Platform.environment['KIWI_TEST_WHISPER_MODEL'] == null ||
        Platform.environment['KIWI_TEST_ASR_PCM'] == null,
  );

  test(
    'Whisper transcribes a staged public fixture',
    () async {
      final shadow = WhisperShadow(
        Platform.environment['KIWI_TEST_WHISPER_MODEL']!,
      );
      try {
        final pcm = await File(Platform.environment['KIWI_TEST_ASR_PCM']!)
            .readAsBytes();
        await shadow.prepare();
        final text = await shadow.compare(pcm);
        expect(text!.toLowerCase(), contains('nightfall'));
      } finally {
        shadow.close();
      }
    },
    skip:
        Platform.environment['KIWI_TEST_WHISPER_MODEL'] == null ||
        Platform.environment['KIWI_TEST_ASR_PCM'] == null,
  );
}

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/verified_models.dart';

void main() {
  test('Kokoro model selection is explicit and rejects unknown files', () {
    expect(kokoroHashesForModel('model.onnx'), same(kokoroModelHashes));
    expect(
      kokoroHashesForModel('model.int8.onnx'),
      same(kokoroInt8ModelHashes),
    );
    expect(
      kokoroHashesForModel('model.fp16.onnx'),
      same(kokoroFp16ModelHashes),
    );
    expect(kokoroFp16ModelHashes.containsKey('model.int8.onnx'), isFalse);
    expect(() => kokoroHashesForModel('unknown.onnx'), throwsFormatException);
  });
  test('same size and timestamp do not bypass re-verification', () async {
    final directory = await Directory.systemTemp.createTemp('kiwi-integrity-');
    try {
      final file = File('${directory.path}/model.bin');
      await file.writeAsString('original');
      final modified = await file.lastModified();
      final hashes = {
        'model.bin': sha256.convert(utf8.encode('original')).toString(),
      };
      await verifyModelFiles(directory.path, hashes);
      await file.writeAsString('replaced');
      await file.setLastModified(modified);
      await expectLater(
        verifyModelFiles(directory.path, hashes),
        throwsFormatException,
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

  test('Pocket TTS manifest pins the verified streaming decoder graph', () {
    expect(pocketTtsModelHashes.keys.toSet(), {
      'pt_flowlm_fused_fp16.tflite',
      'pt_flowlm_prefill_fp16.tflite',
      'pt_mimi_dec_tx_fp16.tflite',
      'pt_mimi_deconly_fp16.tflite',
      'pt_embed_f16.bin',
      'pt_input_linear_f32.bin',
      'pt_bos_input_f32.bin',
      'pt_neutral_latent_f32.bin',
      'pt_tokenizer.tsv',
      'pt_voice_alba.bin',
    });
    expect(
      pocketTtsModelHashes['pt_mimi_deconly_fp16.tflite'],
      '75944c2c3b779bbff18cf8e46fa580eef900b5ff8136c95fca5dbbe2ce92409e',
    );
    expect(
      pocketTtsModelHashes['pt_mimi_dec_tx_fp16.tflite'],
      'ec2ecedb480119f4bbfa1a75c7c7d18cc19e76bf4470ada77d20b40f917ea9ed',
    );
    expect(
      pocketTtsModelHashes['pt_flowlm_prefill_fp16.tflite'],
      'a88a0464d72fc91dfb8f2f10cf9403ab79109ce40710b9788e8179f85a68176e',
    );
    expect(
      pocketTtsModelHashes.values.every(
        (hash) => RegExp(r'^[a-f0-9]{64}$').hasMatch(hash),
      ),
      isTrue,
    );
  });

  test('injected digest runner is compared exactly and fails closed', () async {
    final directory = await Directory.systemTemp.createTemp(
      'kiwi-native-hash-',
    );
    try {
      final file = File('${directory.path}/model.bin');
      await file.writeAsString('original');
      final digest = sha256.convert(utf8.encode('original')).toString();
      final hashes = {'model.bin': digest};
      final expectedDir = Directory(directory.path).absolute.path;
      var calls = 0;
      await verifyModelFiles(
        directory.path,
        hashes,
        hashesOfFiles: (dir, names) async {
          calls++;
          expect(dir, expectedDir);
          expect(names, ['model.bin']);
          return {'model.bin': digest};
        },
      );
      expect(calls, 1);
      await expectLater(
        verifyModelFiles(
          directory.path,
          hashes,
          hashesOfFiles: (_, _) async => {},
        ),
        throwsFormatException,
      );
      await expectLater(
        verifyModelFiles(
          directory.path,
          hashes,
          hashesOfFiles: (_, _) async => {'model.bin': '0' * 64},
        ),
        throwsFormatException,
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });
}

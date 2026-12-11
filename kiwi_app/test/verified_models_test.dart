import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/verified_models.dart';

void main() {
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
}

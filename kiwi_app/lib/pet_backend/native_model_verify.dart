import 'package:flutter/services.dart';

import 'verified_models.dart';

/// Android bridge to KiwiModelVerifyBridge.kt. Computes SHA-256 digests with
/// Conscrypt's native implementation off the UI thread; the pinned manifest
/// comparison remains in Dart in [verifyModelFiles].
class NativeModelHasher {
  static const _channel = MethodChannel('kiwi/model_verify');

  static Future<Map<String, String>> hashFiles(
    String directory,
    List<String> names,
  ) async {
    if (directory.isEmpty || names.isEmpty || names.length > 64) {
      throw const FormatException('Invalid model verification request.');
    }
    final dynamic raw;
    try {
      raw = await _channel.invokeMethod<dynamic>('sha256', {
        'directory': directory,
        'files': names,
      });
    } on PlatformException catch (error) {
      throw FormatException(
        error.message ?? 'Model digest verification failed.',
      );
    } on MissingPluginException {
      throw const FormatException('Model verification bridge unavailable.');
    }
    if (raw is! Map) {
      throw const FormatException('Invalid model digest response.');
    }
    final digests = <String, String>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String ||
          value is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(value)) {
        throw const FormatException('Invalid model digest response.');
      }
      digests[key] = value;
    }
    if (digests.length != names.length ||
        names.any((name) => !digests.containsKey(name))) {
      throw const FormatException('Incomplete model digest response.');
    }
    return digests;
  }
}

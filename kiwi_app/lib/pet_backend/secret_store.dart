import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Android implementation uses flutter_secure_storage's Keystore-backed
/// encryption. It is never initialized or populated automatically.
class PlatformSecretStore implements SecretStore {
  PlatformSecretStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();
  final FlutterSecureStorage _storage;
  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

class OpenRouterKeyVault {
  OpenRouterKeyVault(this._store);
  static const _key = 'openrouter_api_key_v1';
  final SecretStore _store;

  Future<void> save(String value) async {
    if (value.length < 8 ||
        value.length > 512 ||
        value.contains(RegExp(r'[\x00-\x20\x7f]'))) {
      throw ArgumentError('Invalid provider credential.');
    }
    await _store.write(_key, value);
  }

  Future<String> read() async {
    final value = await _store.read(_key);
    if (value == null || value.isEmpty) {
      throw StateError('OpenRouter credential is not configured.');
    }
    return value;
  }

  Future<void> delete() => _store.delete(_key);
}

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/secret_store.dart';

class FakeSecretStore implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  test(
    'credential vault validates, reads and explicitly deletes keys',
    () async {
      final storage = FakeSecretStore();
      final vault = OpenRouterKeyVault(storage);
      await expectLater(vault.read(), throwsStateError);
      await expectLater(vault.save('bad\nsecret'), throwsArgumentError);
      await expectLater(vault.save('tiny'), throwsArgumentError);
      expect(storage.values, isEmpty);
      await vault.save('synthetic-key-for-test');
      expect(await vault.read(), 'synthetic-key-for-test');
      await vault.delete();
      await expectLater(vault.read(), throwsStateError);
    },
  );
}

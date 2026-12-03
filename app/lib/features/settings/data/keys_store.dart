import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'keys_store.g.dart';

/// API keys in the macOS Keychain, nowhere else. Names match `PUT /v1/keys`.
class KeysStore {
  KeysStore([FlutterSecureStorage? storage])
      : _s = storage ??
            const FlutterSecureStorage(
              // The login keychain: no keychain-access-groups entitlement or provisioning profile needed.
              mOptions: MacOsOptions(usesDataProtectionKeychain: false, accountName: 'AIDubStudio'),
            );

  static const names = ['gemini', 'groq', 'kaggle'];
  static const labels = {'gemini': 'Gemini API key', 'groq': 'Groq API key', 'kaggle': 'Kaggle API token'};
  final FlutterSecureStorage _s;

  Future<Map<String, String?>> readAll() async => {for (final n in names) n: await _s.read(key: 'key.$n')};

  Future<void> write(String name, String? value) async {
    final v = value?.trim() ?? '';
    if (v.isEmpty) {
      await _s.delete(key: 'key.$name');
    } else {
      await _s.write(key: 'key.$name', value: v);
    }
  }
}

@Riverpod(keepAlive: true)
KeysStore keysStore(Ref ref) => KeysStore();

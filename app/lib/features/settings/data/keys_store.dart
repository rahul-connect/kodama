import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'keys_store.g.dart';

/// API keys in the macOS Keychain; on Windows in flutter_secure_storage's store (its encryption key lives in the
/// Windows Credential Manager, the encrypted values in the app's folder). Nowhere else. Names match `PUT /v1/keys`.
class KeysStore {
  KeysStore([FlutterSecureStorage? storage, FlutterSecureStorage? legacy])
    : _s = storage ?? const FlutterSecureStorage(mOptions: _options),
      // The old items exist only on macOS (the Keychain service name changed). Elsewhere both would be the same
      // store, and the migration would delete what it just read.
      _legacy = legacy ?? (storage == null && Platform.isMacOS ? const FlutterSecureStorage(mOptions: _oldOptions) : null);

  // The login keychain: no keychain-access-groups entitlement or provisioning profile needed.
  static const _options = MacOsOptions(usesDataProtectionKeychain: false, accountName: 'Kodama');
  // Before the M7a rename the items were under "AIDubStudio": moved to "Kodama" on the first read.
  static const _oldOptions = MacOsOptions(usesDataProtectionKeychain: false, accountName: 'AIDubStudio');
  final FlutterSecureStorage? _legacy;
  bool _migrated = false;

  Future<void> _migrate() async {
    final old = _legacy;
    if (_migrated || old == null) return;
    _migrated = true;
    for (final n in names) {
      try {
        final v = await old.read(key: 'key.$n');
        if (v == null) continue;
        if (await _s.read(key: 'key.$n') == null) await _s.write(key: 'key.$n', value: v);
        // Delete the old item only once the new one reads back (so macOS asks about the old item at most once).
        if (await _s.read(key: 'key.$n') != null) await old.delete(key: 'key.$n');
      } catch (_) {
        // the old item cannot be read (e.g. access denied): the user can enter the key again in Settings
      }
    }
  }

  static const names = ['gemini', 'groq', 'kaggle'];
  static const labels = {'gemini': 'Gemini API key', 'groq': 'Groq API key', 'kaggle': 'Kaggle API token'};
  final FlutterSecureStorage _s;

  Future<Map<String, String?>> readAll() async {
    await _migrate();
    return {for (final n in names) n: await _s.read(key: 'key.$n')};
  }

  Future<void> write(String name, String? value) async {
    await _migrate();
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

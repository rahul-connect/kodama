import 'dart:io';

import 'package:flutter/services.dart' show PlatformException;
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

  /// Language-model keys (M7d) and the Kaggle token. Names match `PUT /v1/keys`.
  static const llmNames = ['gemini', 'groq', 'openai', 'anthropic', 'openrouter', 'custom'];
  static const names = [...llmNames, 'kaggle'];
  static const labels = {
    'gemini': 'Gemini API key',
    'groq': 'Groq API key',
    'openai': 'OpenAI API key',
    'anthropic': 'Anthropic API key',
    'openrouter': 'OpenRouter API key',
    'custom': 'Server key',
    'kaggle': 'Kaggle API token',
  };
  final FlutterSecureStorage _s;

  /// Set when macOS refused access (the user pressed Deny / Cancel, or the Keychain is locked). Nothing reads
  /// the Keychain again until the user presses Try again ([retry]), so a refusal never turns into a loop of prompts.
  KeychainDenied? denied;

  /// The user asked to try again after a refusal.
  void retry() => denied = null;

  Future<Map<String, String?>> readAll() async {
    if (denied != null) return {for (final n in names) n: null};
    try {
      await _migrate();
      return {for (final n in names) n: await _s.read(key: 'key.$n')};
    } on PlatformException catch (e) {
      throw denied = KeychainDenied.from(e);
    }
  }

  /// Uninstall: every item of this app (and the old "AIDubStudio" ones). Never throws.
  Future<void> deleteAll() async {
    for (final st in [_s, ?_legacy]) {
      for (final n in names) {
        try {
          await st.delete(key: 'key.$n');
        } catch (_) {
          // gone already, or access refused: nothing more the app can do
        }
      }
    }
  }

  Future<void> write(String name, String? value) async {
    try {
      await _migrate();
      final v = value?.trim() ?? '';
      if (v.isEmpty) {
        await _s.delete(key: 'key.$name');
      } else {
        await _s.write(key: 'key.$name', value: v);
      }
      denied = null;
    } on PlatformException catch (e) {
      throw denied = KeychainDenied.from(e);
    }
  }
}

/// macOS (or Windows) would not let Kodama use its stored keys.
class KeychainDenied implements Exception {
  const KeychainDenied({required this.cancelled, required this.detail});

  /// The user pressed Deny / Cancel in the system's dialog (macOS: -128 / -25293), rather than a locked or broken
  /// Keychain.
  final bool cancelled;
  final String detail;

  factory KeychainDenied.from(PlatformException e) {
    final s = '${e.code} ${e.message ?? ''}';
    return KeychainDenied(cancelled: s.contains('-128') || s.contains('-25293') || s.toLowerCase().contains('cancel'),
        detail: s.trim());
  }

  @override
  String toString() => 'KeychainDenied($detail)';
}

@Riverpod(keepAlive: true)
KeysStore keysStore(Ref ref) => KeysStore();

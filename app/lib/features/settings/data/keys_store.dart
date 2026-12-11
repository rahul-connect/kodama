import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'keys_store.g.dart';

/// API keys in the macOS Keychain; on Windows in flutter_secure_storage's store (its encryption key lives in the
/// Windows Credential Manager, the encrypted values in the app's folder). Nowhere else. Names match `PUT /v1/keys`.
///
/// M8b: every key is in ONE Keychain item ("keys", a JSON map), read once per run and kept in memory, so macOS asks
/// at most once (it asks per item). The per-key items of earlier versions ("key.gemini", …, also the old
/// "AIDubStudio" ones) are moved into it on the first read and deleted once the new item reads back.
class KeysStore {
  KeysStore([FlutterSecureStorage? storage, FlutterSecureStorage? legacy])
    : _s = storage ?? FlutterSecureStorage(mOptions: optionsFor(Platform.environment)),
      // The old items exist only on macOS (the Keychain service name changed). Elsewhere both would be the same
      // store, and the migration would delete what it just read. Never with $KODAMA_HOME (a separate set of items).
      _legacy = legacy ??
          (storage == null && Platform.isMacOS && homeAccount(Platform.environment) == null
              ? const FlutterSecureStorage(mOptions: _oldOptions)
              : null);

  /// `$KODAMA_HOME` isolates the keys too: their own Keychain items ("Kodama (home 1a2b3c4d)"), never the real ones.
  static String? homeAccount(Map<String, String> env) {
    final home = env['KODAMA_HOME'];
    if (home == null || home.isEmpty) return null;
    var h = 0x811c9dc5;
    for (final c in home.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xFFFFFFFF;
    }
    return 'Kodama (home ${h.toRadixString(16).padLeft(8, '0')})';
  }

  static MacOsOptions optionsFor(Map<String, String> env) {
    final account = homeAccount(env);
    return account == null ? _options : MacOsOptions(usesDataProtectionKeychain: false, accountName: account);
  }

  // The login keychain: no keychain-access-groups entitlement or provisioning profile needed.
  static const _options = MacOsOptions(usesDataProtectionKeychain: false, accountName: 'Kodama');
  // Before the M7a rename the items were under "AIDubStudio": moved to "Kodama" on the first read.
  static const _oldOptions = MacOsOptions(usesDataProtectionKeychain: false, accountName: 'AIDubStudio');
  static const item = 'keys';
  final FlutterSecureStorage? _legacy;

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

  /// The keys as last read or written (null: not read yet this run).
  Map<String, String>? _cache;

  /// Set when macOS refused access (the user pressed Deny / Cancel, or the Keychain is locked). Nothing reads
  /// the Keychain again until the user presses Try again ([retry]), so a refusal never turns into a loop of prompts.
  KeychainDenied? denied;

  /// The user asked to try again after a refusal.
  void retry() {
    denied = null;
    _cache = null;
  }

  static Map<String, String> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final m = jsonDecode(raw);
      if (m is Map) {
        return {for (final e in m.entries) if (e.value is String && (e.value as String).isNotEmpty) '${e.key}': e.value as String};
      }
    } catch (_) {
      // a damaged item: treated as empty (the user can enter the keys again)
    }
    return {};
  }

  Future<void> _save(Map<String, String> keys) async {
    if (keys.isEmpty) {
      await _s.delete(key: item);
    } else {
      await _s.write(key: item, value: jsonEncode(keys));
    }
    _cache = Map.of(keys);
  }

  /// The one item, after moving the per-key items of earlier versions into it (each deleted only once the
  /// combined item reads back with its value).
  Future<Map<String, String>> _load() async {
    if (_cache != null) return _cache!;
    final keys = _decode(await _s.read(key: item));
    final moved = <(FlutterSecureStorage, String)>[];
    for (final st in [_s, ?_legacy]) {
      for (final n in names) {
        try {
          final v = await st.read(key: 'key.$n');
          if (v == null) continue;
          if (!keys.containsKey(n) && v.trim().isNotEmpty) keys[n] = v.trim(); // the newest store wins: read first
          moved.add((st, n));
        } catch (_) {
          // an old item that cannot be read (e.g. access denied): the user can enter the key again in Settings
        }
      }
    }
    if (moved.isNotEmpty) {
      try {
        await _save(keys);
        final back = _decode(await _s.read(key: item));
        for (final (st, n) in moved) {
          if (keys[n] == null || back[n] == keys[n]) await st.delete(key: 'key.$n');
        }
      } catch (_) {
        // the combined item could not be written / read back: the old items stay, nothing is lost
      }
    }
    return _cache = keys;
  }

  Future<Map<String, String?>> readAll() async {
    if (denied != null) return {for (final n in names) n: null};
    try {
      final k = await _load();
      return {for (final n in names) n: k[n]};
    } on PlatformException catch (e) {
      throw denied = KeychainDenied.from(e);
    }
  }

  /// Uninstall: every item of this app (and the old per-key / "AIDubStudio" ones). Never throws.
  Future<void> deleteAll() async {
    _cache = null;
    for (final st in [_s, ?_legacy]) {
      for (final k in [item, for (final n in names) 'key.$n']) {
        try {
          await st.delete(key: k);
        } catch (_) {
          // gone already, or access refused: nothing more the app can do
        }
      }
    }
  }

  Future<void> write(String name, String? value) async {
    try {
      final keys = Map.of(await _load());
      final v = value?.trim() ?? '';
      if (v.isEmpty) {
        keys.remove(name);
      } else {
        keys[name] = v;
      }
      await _save(keys);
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

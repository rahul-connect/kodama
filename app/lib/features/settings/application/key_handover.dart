import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/permissions/permissions.dart';
import '../data/keys_store.dart';

part 'key_handover.g.dart';

/// Hands the Keychain's keys to the engine (`PUT /v1/keys`) every time an engine comes up,
/// and again after Settings saves them. The result is only where each key comes from.
///
/// M7d: the Keychain is read only while [keychainGateProvider] is open. After an update of an ad-hoc signed build
/// Kodama first says that macOS will ask once more; when macOS refuses, nothing reads again until Try again.
@Riverpod(keepAlive: true)
Future<KeySources?> keyHandover(Ref ref) async {
  final api = ref.watch(engineApiProvider);
  if (api == null) return null;
  final gate = ref.watch(keychainGateProvider);
  if (gate != KeychainGate.open) return api.getKeys();
  final store = ref.read(keysStoreProvider);
  final Map<String, String?> keys;
  try {
    keys = await store.readAll();
  } on KeychainDenied catch (e) {
    scheduleMicrotask(() => ref.read(keychainGateProvider.notifier).deny(cancelled: e.cancelled));
    return api.getKeys();
  }
  // null = "no app value": the engine falls back to .env (dev) or reports the key as missing.
  return api.putKeys(keys);
}

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../data/keys_store.dart';

part 'key_handover.g.dart';

/// Hands the Keychain's keys to the engine (`PUT /v1/keys`) every time an engine comes up,
/// and again after Settings saves them. The result is only where each key comes from.
@Riverpod(keepAlive: true)
Future<KeySources?> keyHandover(Ref ref) async {
  final api = ref.watch(engineApiProvider);
  if (api == null) return null;
  final keys = await ref.read(keysStoreProvider).readAll();
  // null = "no app value": the engine falls back to .env (dev) or reports the key as missing.
  return api.putKeys(keys);
}

// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'keys_store.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning

@ProviderFor(keysStore)
final keysStoreProvider = KeysStoreProvider._();

final class KeysStoreProvider
    extends $FunctionalProvider<KeysStore, KeysStore, KeysStore>
    with $Provider<KeysStore> {
  KeysStoreProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'keysStoreProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$keysStoreHash();

  @$internal
  @override
  $ProviderElement<KeysStore> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  KeysStore create(Ref ref) {
    return keysStore(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(KeysStore value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<KeysStore>(value),
    );
  }
}

String _$keysStoreHash() => r'fba0f6e9066ad6ad1d35593179882790aae8e913';

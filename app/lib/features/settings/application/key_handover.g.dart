// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'key_handover.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// Hands the Keychain's keys to the engine (`PUT /v1/keys`) every time an engine comes up,
/// and again after Settings saves them. The result is only where each key comes from.

@ProviderFor(keyHandover)
final keyHandoverProvider = KeyHandoverProvider._();

/// Hands the Keychain's keys to the engine (`PUT /v1/keys`) every time an engine comes up,
/// and again after Settings saves them. The result is only where each key comes from.

final class KeyHandoverProvider
    extends
        $FunctionalProvider<
          AsyncValue<KeySources?>,
          KeySources?,
          FutureOr<KeySources?>
        >
    with $FutureModifier<KeySources?>, $FutureProvider<KeySources?> {
  /// Hands the Keychain's keys to the engine (`PUT /v1/keys`) every time an engine comes up,
  /// and again after Settings saves them. The result is only where each key comes from.
  KeyHandoverProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'keyHandoverProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$keyHandoverHash();

  @$internal
  @override
  $FutureProviderElement<KeySources?> $createElement(
    $ProviderPointer pointer,
  ) => $FutureProviderElement(pointer);

  @override
  FutureOr<KeySources?> create(Ref ref) {
    return keyHandover(ref);
  }
}

String _$keyHandoverHash() => r'eafd7534703a96096a0fc238a120d3b071cf1311';

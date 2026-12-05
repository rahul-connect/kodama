// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'key_handover.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// Hands the Keychain's keys to the engine (`PUT /v1/keys`) every time an engine comes up,
/// and again after Settings saves them. The result is only where each key comes from.
///
/// M7d: the Keychain is read only while [keychainGateProvider] is open. After an update of an ad-hoc signed build
/// Kodama first says that macOS will ask once more; when macOS refuses, nothing reads again until Try again.

@ProviderFor(keyHandover)
final keyHandoverProvider = KeyHandoverProvider._();

/// Hands the Keychain's keys to the engine (`PUT /v1/keys`) every time an engine comes up,
/// and again after Settings saves them. The result is only where each key comes from.
///
/// M7d: the Keychain is read only while [keychainGateProvider] is open. After an update of an ad-hoc signed build
/// Kodama first says that macOS will ask once more; when macOS refuses, nothing reads again until Try again.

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
  ///
  /// M7d: the Keychain is read only while [keychainGateProvider] is open. After an update of an ad-hoc signed build
  /// Kodama first says that macOS will ask once more; when macOS refuses, nothing reads again until Try again.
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

String _$keyHandoverHash() => r'd6db96cf72dbb0142f8d2461340fd02b340d78d7';

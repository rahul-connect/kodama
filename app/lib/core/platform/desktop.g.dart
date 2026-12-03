// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'desktop.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning

@ProviderFor(desktop)
final desktopProvider = DesktopProvider._();

final class DesktopProvider
    extends $FunctionalProvider<Desktop, Desktop, Desktop>
    with $Provider<Desktop> {
  DesktopProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'desktopProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$desktopHash();

  @$internal
  @override
  $ProviderElement<Desktop> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  Desktop create(Ref ref) {
    return desktop(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(Desktop value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<Desktop>(value),
    );
  }
}

String _$desktopHash() => r'e0330c2bd2eebd632fc206cac00c04bb6b989e19';

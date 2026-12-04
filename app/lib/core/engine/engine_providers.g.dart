// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'engine_providers.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// The one engine process of this app. main() starts it; the quit handler stops it.

@ProviderFor(engineSupervisor)
final engineSupervisorProvider = EngineSupervisorProvider._();

/// The one engine process of this app. main() starts it; the quit handler stops it.

final class EngineSupervisorProvider
    extends
        $FunctionalProvider<
          EngineSupervisor,
          EngineSupervisor,
          EngineSupervisor
        >
    with $Provider<EngineSupervisor> {
  /// The one engine process of this app. main() starts it; the quit handler stops it.
  EngineSupervisorProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'engineSupervisorProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$engineSupervisorHash();

  @$internal
  @override
  $ProviderElement<EngineSupervisor> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  EngineSupervisor create(Ref ref) {
    return engineSupervisor(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(EngineSupervisor value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<EngineSupervisor>(value),
    );
  }
}

String _$engineSupervisorHash() => r'3ec17b18a4913eda0e1a5c8ff2a0692997cfb255';

@ProviderFor(engineStatus)
final engineStatusProvider = EngineStatusProvider._();

final class EngineStatusProvider
    extends
        $FunctionalProvider<
          AsyncValue<EngineStatus>,
          EngineStatus,
          Stream<EngineStatus>
        >
    with $FutureModifier<EngineStatus>, $StreamProvider<EngineStatus> {
  EngineStatusProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'engineStatusProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$engineStatusHash();

  @$internal
  @override
  $StreamProviderElement<EngineStatus> $createElement(
    $ProviderPointer pointer,
  ) => $StreamProviderElement(pointer);

  @override
  Stream<EngineStatus> create(Ref ref) {
    return engineStatus(ref);
  }
}

String _$engineStatusHash() => r'2c2522c4cd115fe68b8bf2556624228cfca137e9';

/// Port + token of the running engine, or null while it is (re)starting.

@ProviderFor(engineConnection)
final engineConnectionProvider = EngineConnectionProvider._();

/// Port + token of the running engine, or null while it is (re)starting.

final class EngineConnectionProvider
    extends
        $FunctionalProvider<
          EngineConnection?,
          EngineConnection?,
          EngineConnection?
        >
    with $Provider<EngineConnection?> {
  /// Port + token of the running engine, or null while it is (re)starting.
  EngineConnectionProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'engineConnectionProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$engineConnectionHash();

  @$internal
  @override
  $ProviderElement<EngineConnection?> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  EngineConnection? create(Ref ref) {
    return engineConnection(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(EngineConnection? value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<EngineConnection?>(value),
    );
  }
}

String _$engineConnectionHash() => r'4e32f1f32122e8c49b499ec3f24f0f7e8be852ba';

/// The HTTP API, or null while there is no engine. Tests override this with a fake.

@ProviderFor(engineApi)
final engineApiProvider = EngineApiProvider._();

/// The HTTP API, or null while there is no engine. Tests override this with a fake.

final class EngineApiProvider
    extends $FunctionalProvider<EngineApi?, EngineApi?, EngineApi?>
    with $Provider<EngineApi?> {
  /// The HTTP API, or null while there is no engine. Tests override this with a fake.
  EngineApiProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'engineApiProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$engineApiHash();

  @$internal
  @override
  $ProviderElement<EngineApi?> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  EngineApi? create(Ref ref) {
    return engineApi(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(EngineApi? value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<EngineApi?>(value),
    );
  }
}

String _$engineApiHash() => r'0d575ca56f071fc9ea35b856ca5ae65390d631ff';

/// The event stream (reconnects by itself). Tests override this with a fake.

@ProviderFor(engineEvents)
final engineEventsProvider = EngineEventsProvider._();

/// The event stream (reconnects by itself). Tests override this with a fake.

final class EngineEventsProvider
    extends $FunctionalProvider<EngineEvents?, EngineEvents?, EngineEvents?>
    with $Provider<EngineEvents?> {
  /// The event stream (reconnects by itself). Tests override this with a fake.
  EngineEventsProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'engineEventsProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$engineEventsHash();

  @$internal
  @override
  $ProviderElement<EngineEvents?> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  EngineEvents? create(Ref ref) {
    return engineEvents(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(EngineEvents? value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<EngineEvents?>(value),
    );
  }
}

String _$engineEventsHash() => r'6f3c862bc01b53fe65140b5831ccebf87593bc78';

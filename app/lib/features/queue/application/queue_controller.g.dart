// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'queue_controller.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// The library / queue: every job of the engine, kept live by the event stream.

@ProviderFor(Queue)
final queueProvider = QueueProvider._();

/// The library / queue: every job of the engine, kept live by the event stream.
final class QueueProvider extends $NotifierProvider<Queue, QueueState> {
  /// The library / queue: every job of the engine, kept live by the event stream.
  QueueProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'queueProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$queueHash();

  @$internal
  @override
  Queue create() => Queue();

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(QueueState value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<QueueState>(value),
    );
  }
}

String _$queueHash() => r'6f5893f59415132f47e7ac584fe4ede583213c2a';

/// The library / queue: every job of the engine, kept live by the event stream.

abstract class _$Queue extends $Notifier<QueueState> {
  QueueState build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<QueueState, QueueState>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<QueueState, QueueState>,
              QueueState,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}

/// The job's video frame (engine-made JPEG), cached for the session.

@ProviderFor(thumbnail)
final thumbnailProvider = ThumbnailFamily._();

/// The job's video frame (engine-made JPEG), cached for the session.

final class ThumbnailProvider
    extends
        $FunctionalProvider<
          AsyncValue<Uint8List?>,
          Uint8List?,
          FutureOr<Uint8List?>
        >
    with $FutureModifier<Uint8List?>, $FutureProvider<Uint8List?> {
  /// The job's video frame (engine-made JPEG), cached for the session.
  ThumbnailProvider._({
    required ThumbnailFamily super.from,
    required String super.argument,
  }) : super(
         retry: null,
         name: r'thumbnailProvider',
         isAutoDispose: false,
         dependencies: null,
         $allTransitiveDependencies: null,
       );

  @override
  String debugGetCreateSourceHash() => _$thumbnailHash();

  @override
  String toString() {
    return r'thumbnailProvider'
        ''
        '($argument)';
  }

  @$internal
  @override
  $FutureProviderElement<Uint8List?> $createElement($ProviderPointer pointer) =>
      $FutureProviderElement(pointer);

  @override
  FutureOr<Uint8List?> create(Ref ref) {
    final argument = this.argument as String;
    return thumbnail(ref, argument);
  }

  @override
  bool operator ==(Object other) {
    return other is ThumbnailProvider && other.argument == argument;
  }

  @override
  int get hashCode {
    return argument.hashCode;
  }
}

String _$thumbnailHash() => r'df1776c53ec35450deef3dbcc680e5a012d8efa0';

/// The job's video frame (engine-made JPEG), cached for the session.

final class ThumbnailFamily extends $Family
    with $FunctionalFamilyOverride<FutureOr<Uint8List?>, String> {
  ThumbnailFamily._()
    : super(
        retry: null,
        name: r'thumbnailProvider',
        dependencies: null,
        $allTransitiveDependencies: null,
        isAutoDispose: false,
      );

  /// The job's video frame (engine-made JPEG), cached for the session.

  ThumbnailProvider call(String jobId) =>
      ThumbnailProvider._(argument: jobId, from: this);

  @override
  String toString() => r'thumbnailProvider';
}

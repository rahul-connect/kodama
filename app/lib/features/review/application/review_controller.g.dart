// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'review_controller.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
/// (one re-dub of only those lines in one GPU run).

@ProviderFor(Review)
final reviewProvider = ReviewFamily._();

/// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
/// (one re-dub of only those lines in one GPU run).
final class ReviewProvider extends $AsyncNotifierProvider<Review, ReviewState> {
  /// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
  /// (one re-dub of only those lines in one GPU run).
  ReviewProvider._({
    required ReviewFamily super.from,
    required String super.argument,
  }) : super(
         retry: null,
         name: r'reviewProvider',
         isAutoDispose: true,
         dependencies: null,
         $allTransitiveDependencies: null,
       );

  @override
  String debugGetCreateSourceHash() => _$reviewHash();

  @override
  String toString() {
    return r'reviewProvider'
        ''
        '($argument)';
  }

  @$internal
  @override
  Review create() => Review();

  @override
  bool operator ==(Object other) {
    return other is ReviewProvider && other.argument == argument;
  }

  @override
  int get hashCode {
    return argument.hashCode;
  }
}

String _$reviewHash() => r'83d8f47f28986b8e6a8e0421bc5828b10087f0d9';

/// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
/// (one re-dub of only those lines in one GPU run).

final class ReviewFamily extends $Family
    with
        $ClassFamilyOverride<
          Review,
          AsyncValue<ReviewState>,
          ReviewState,
          FutureOr<ReviewState>,
          String
        > {
  ReviewFamily._()
    : super(
        retry: null,
        name: r'reviewProvider',
        dependencies: null,
        $allTransitiveDependencies: null,
        isAutoDispose: true,
      );

  /// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
  /// (one re-dub of only those lines in one GPU run).

  ReviewProvider call(String jobId) =>
      ReviewProvider._(argument: jobId, from: this);

  @override
  String toString() => r'reviewProvider';
}

/// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
/// (one re-dub of only those lines in one GPU run).

abstract class _$Review extends $AsyncNotifier<ReviewState> {
  late final _$args = ref.$arg as String;
  String get jobId => _$args;

  FutureOr<ReviewState> build(String jobId);
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<AsyncValue<ReviewState>, ReviewState>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<AsyncValue<ReviewState>, ReviewState>,
              AsyncValue<ReviewState>,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, () => build(_$args));
  }
}

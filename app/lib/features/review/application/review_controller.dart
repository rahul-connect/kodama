import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../queue/application/queue_controller.dart';

part 'review_controller.g.dart';

/// A fix the user made to one line, not yet sent: only the changed fields.
class LineFix {
  const LineFix({this.dubText, this.character, this.skip});

  final String? dubText, character;
  final bool? skip;

  bool get isEmpty => dubText == null && character == null && skip == null;

  Map<String, Object?> toJson(int id) =>
      {'id': id, 'dub_text': ?dubText, 'character': ?character, 'skip': ?skip};
}

class ReviewState {
  const ReviewState({
    required this.media,
    required this.lines,
    this.names = const [],
    this.fixes = const {},
    this.nameFixes = const {},
    this.onlyFlagged = false,
    this.estimate,
    this.applying = false,
    this.error,
  });

  /// `null` while the job has no video (e.g. it is being re-dubbed and was never finished).
  final MediaInfo? media;
  final LinesInfo lines;
  final List<NameInfo> names;

  /// Pending changes, collected here until "Apply fixes".
  final Map<int, LineFix> fixes;

  /// Name → how to say it (`null`: back to automatic).
  final Map<String, String?> nameFixes;
  final bool onlyFlagged;
  final RedubEstimate? estimate;
  final bool applying;
  final ApiError? error;

  int get flaggedCount => lines.lines.where((l) => l.flagged).length;
  List<ReviewLine> get shown => onlyFlagged ? lines.lines.where((l) => l.flagged).toList() : lines.lines;

  /// Lines the next re-dub regenerates: fixed here, saved earlier but not re-dubbed, or using a renamed name.
  List<int> get redubIds {
    final ids = <int>{
      ...fixes.keys,
      ...lines.lines.where((l) => l.pending).map((l) => l.id),
      for (final n in names.where((n) => nameFixes.containsKey(n.name))) ...n.lines,
    };
    return ids.toList()..sort();
  }

  int get pendingCount => fixes.length + nameFixes.length + lines.lines.where((l) => l.pending && !fixes.containsKey(l.id)).length;

  /// The line as the user will get it (with the local fix applied).
  ReviewLine view(ReviewLine l) {
    final f = fixes[l.id];
    if (f == null) return l;
    return ReviewLine(
      id: l.id,
      start: l.start,
      end: l.end,
      subText: l.subText,
      dubText: f.dubText ?? l.dubText,
      character: f.character ?? l.character,
      emotion: l.emotion,
      skip: f.skip ?? l.skip,
      flags: l.flags,
      warnings: l.warnings,
      heard: l.heard,
      pending: true,
    );
  }

  ReviewState copyWith({
    MediaInfo? media,
    LinesInfo? lines,
    List<NameInfo>? names,
    Map<int, LineFix>? fixes,
    Map<String, String?>? nameFixes,
    bool? onlyFlagged,
    RedubEstimate? estimate,
    bool clearEstimate = false,
    bool? applying,
    ApiError? error,
    bool clearError = false,
  }) =>
      ReviewState(
        media: media ?? this.media,
        lines: lines ?? this.lines,
        names: names ?? this.names,
        fixes: fixes ?? this.fixes,
        nameFixes: nameFixes ?? this.nameFixes,
        onlyFlagged: onlyFlagged ?? this.onlyFlagged,
        estimate: clearEstimate ? null : (estimate ?? this.estimate),
        applying: applying ?? this.applying,
        error: clearError ? null : (error ?? this.error),
      );
}

/// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
/// (one re-dub of only those lines in one GPU run).
@riverpod
class Review extends _$Review {
  int _estimateRun = 0;

  @override
  Future<ReviewState> build(String jobId) async {
    final api = ref.watch(engineApiProvider);
    if (api == null) throw const ApiError('engine_down', 'The engine is not running.', 'Wait a moment, or restart it in Settings.');
    final (media, lines, names) = await (api.media(jobId), api.lines(jobId), api.names(jobId)).wait;
    final s = ReviewState(media: media, lines: lines, names: names);
    if (s.redubIds.isNotEmpty) unawaited(Future.microtask(_estimate));
    return s;
  }

  ReviewState? get _s => state.value;

  void setOnlyFlagged(bool v) {
    final s = _s;
    if (s != null) state = AsyncData(s.copyWith(onlyFlagged: v));
  }

  /// Save a fix for a line; fields equal to the line as it is are dropped (so undoing an edit clears it).
  void fix(int id, {String? dubText, String? character, bool? skip}) {
    final s = _s;
    if (s == null) return;
    final l = s.lines.lines.firstWhere((x) => x.id == id);
    final f = LineFix(
      dubText: dubText == null || dubText.trim() == l.dubText ? null : dubText.trim(),
      character: character == null || character == l.character ? null : character,
      skip: skip == null || skip == l.skip ? null : skip,
    );
    final fixes = {...s.fixes}..remove(id);
    if (!f.isEmpty) fixes[id] = f;
    state = AsyncData(s.copyWith(fixes: fixes, clearError: true));
    _estimate();
  }

  /// How to say a name for the whole series; `null` = back to automatic.
  void setName(String name, String? say) {
    final s = _s;
    if (s == null) return;
    final n = s.names.firstWhere((x) => x.name == name);
    final t = say?.trim();
    final m = {...s.nameFixes}..remove(name);
    if (t == null ? n.setByYou : (t.isNotEmpty && t != n.say)) m[name] = t;
    state = AsyncData(s.copyWith(nameFixes: m, clearError: true));
    _estimate();
  }

  void discard() {
    final s = _s;
    if (s == null) return;
    state = AsyncData(s.copyWith(fixes: const {}, nameFixes: const {}, clearEstimate: true, clearError: true));
    _estimate();
  }

  Future<void> _estimate() async {
    final run = ++_estimateRun;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final s = _s, api = ref.read(engineApiProvider);
    if (run != _estimateRun || s == null || api == null) return;
    final ids = s.redubIds;
    if (ids.isEmpty) {
      state = AsyncData(s.copyWith(clearEstimate: true));
      return;
    }
    try {
      final e = await api.redubEstimate(jobId, ids);
      if (run == _estimateRun && _s != null) state = AsyncData(_s!.copyWith(estimate: e));
    } on ApiError {
      // no estimate: the button still works
    }
  }

  /// Send the fixes and start one re-dub of only the affected lines.
  Future<bool> apply() async {
    final s = _s, api = ref.read(engineApiProvider);
    if (s == null || api == null || s.redubIds.isEmpty) return false;
    state = AsyncData(s.copyWith(applying: true, clearError: true));
    try {
      final ids = s.redubIds;
      var lines = s.lines;
      if (s.fixes.isNotEmpty) {
        lines = await api.patchLines(jobId, [for (final e in s.fixes.entries) e.value.toJson(e.key)]);
      }
      var names = s.names;
      if (s.nameFixes.isNotEmpty) names = await api.setNames(jobId, s.nameFixes);
      final job = await api.redub(jobId, ids);
      ref.read(queueProvider.notifier).put(job);
      state = AsyncData(s.copyWith(
          lines: lines, names: names, fixes: const {}, nameFixes: const {}, applying: false, clearEstimate: true));
      return true;
    } on ApiError catch (e) {
      // what was saved stays saved in the engine (shown as pending after a reload)
      state = AsyncData((_s ?? s).copyWith(applying: false, error: e));
      return false;
    }
  }
}

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/api/engine_api.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/prefs/app_prefs.dart';

/// Lines the user marked while watching (M, or Mark on a line), per job: a note to self ("look at this later"), not a
/// fix. Saved in the engine's job database (`PUT /v1/jobs/{id}/review` `marks`), so they survive a quit, a crash or
/// an engine restart; marks an older app kept in its settings move there once.
class Marks extends Notifier<Set<int>> {
  Marks(this.jobId);

  final String jobId;

  String get _oldKey => 'marks_$jobId';
  bool _touched = false;

  @override
  Set<int> build() {
    final api = ref.watch(engineApiProvider);
    final old = {for (final s in ref.read(sharedPrefsProvider).getStringList(_oldKey) ?? const <String>[]) ?int.tryParse(s)};
    if (api != null) unawaited(_load(api, old));
    return old;
  }

  Future<void> _load(EngineApi api, Set<int> old) async {
    try {
      final w = await api.reviewWork(jobId);
      if (_touched) return;  // the user marked a line meanwhile: that is the newest
      final all = {...w.marks, ...old};
      state = all;
      if (old.isNotEmpty) {
        await api.saveReviewWork(jobId, {'marks': all.toList()..sort()});
        await ref.read(sharedPrefsProvider).remove(_oldKey);
      }
    } on ApiError {
      // an older engine: the marks stay as they are
    }
  }

  void toggle(int id) {
    _touched = true;
    final next = {...state};
    next.contains(id) ? next.remove(id) : next.add(id);
    state = next;
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    unawaited(api.saveReviewWork(jobId, {'marks': next.toList()..sort()}).then((_) {}, onError: (_) {}));
  }
}

final marksProvider = NotifierProvider.family<Marks, Set<int>, String>(Marks.new);

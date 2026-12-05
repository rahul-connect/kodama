import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/prefs/app_prefs.dart';

/// Lines the user marked while watching (M, or Mark on a line), per job. Kept on this Mac only (app settings);
/// a mark is a note to self ("look at this later"), not a fix, so the engine never sees it.
class Marks extends Notifier<Set<int>> {
  Marks(this.jobId);

  final String jobId;

  String get _key => 'marks_$jobId';

  @override
  Set<int> build() =>
      {for (final s in ref.read(sharedPrefsProvider).getStringList(_key) ?? const <String>[]) ?int.tryParse(s)};

  void toggle(int id) {
    final next = {...state};
    next.contains(id) ? next.remove(id) : next.add(id);
    state = next;
    ref.read(sharedPrefsProvider).setStringList(_key, [for (final i in next.toList()..sort()) '$i']);
  }
}

final marksProvider = NotifierProvider.family<Marks, Set<int>, String>(Marks.new);

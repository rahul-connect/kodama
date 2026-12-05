import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models.dart';
import '../engine/engine_providers.dart';
import 'app_prefs.dart';

/// Before the M7a rename dubs went to ~/Movies/AI Dub Studio.
String oldOutputDir() => '${Platform.environment['HOME'] ?? ''}/Movies/AI Dub Studio';

const outputsMovedPref = 'outputs_moved';

/// M7d fixes: once, when an engine is up, the dubs in the old default folder move into ~/Movies/Kodama and their
/// jobs follow (`POST /v1/output/move`; the engine removes the old folder when it is empty). Only when the user's
/// output folder was the old default (or never set): a folder the user chose is left alone. Returns the number of
/// files moved (null: nothing to do).
final outputMoveProvider = FutureProvider<int?>((ref) async {
  final api = ref.watch(engineApiProvider);
  if (api == null) return null;
  final sp = ref.read(sharedPrefsProvider);
  if (sp.getBool(outputsMovedPref) ?? false) return null;
  final saved = sp.getString('output_dir');
  if (saved != null && saved != oldOutputDir() && saved != defaultOutputDir()) {
    await sp.setBool(outputsMovedPref, true); // the user's own folder
    return null;
  }
  try {
    final moved = await api.moveOutputs(oldOutputDir(), defaultOutputDir());
    if (saved == oldOutputDir()) await ref.read(prefsProvider.notifier).setOutputDir(defaultOutputDir());
    await sp.setBool(outputsMovedPref, true);
    return moved;
  } on ApiError {
    return null; // tried again with the next engine
  }
});

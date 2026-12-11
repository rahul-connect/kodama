import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

/// `$KODAMA_HOME` isolates everything: with it set, the app's settings (setup done, GPU order, output folder, …)
/// live in `<KODAMA_HOME>/app_settings.json` instead of the user's real macOS / Windows preferences, so a fresh
/// folder shows the setup wizard and never touches the real settings. Call before `SharedPreferences.getInstance`.
Future<String?> useHomePrefs([Map<String, String>? env]) async {
  final home = (env ?? Platform.environment)['KODAMA_HOME'];
  if (home == null || home.isEmpty) return null;
  final file = p.join(home, 'app_settings.json');
  SharedPreferencesStorePlatform.instance = await FilePrefsStore.open(file);
  return file;
}

/// A shared_preferences store in one JSON file (written after every change).
class FilePrefsStore extends InMemorySharedPreferencesStore {
  FilePrefsStore._(this.path, Map<String, Object> data) : super.withData(data);

  final String path;

  static Future<FilePrefsStore> open(String path) async {
    final f = File(path);
    final data = <String, Object>{};
    if (f.existsSync()) {
      try {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        for (final e in j.entries) {
          final v = e.value;
          if (v is List) {
            data[e.key] = [for (final x in v) '$x'];
          } else if (v != null) {
            data[e.key] = v as Object;
          }
        }
      } on FormatException {
        // a broken file: start over (it is only settings)
      }
    }
    return FilePrefsStore._(path, data);
  }

  Future<bool> _save() async {
    final all = await getAllWithParameters(GetAllParameters(filter: PreferencesFilter(prefix: '')));
    final f = File(path);
    await f.parent.create(recursive: true);
    final tmp = File('$path.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent(' ').convert(all));
    await tmp.rename(path);
    return true;
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      await super.setValue(valueType, key, value) && await _save();

  @override
  Future<bool> remove(String key) async => await super.remove(key) && await _save();

  @override
  Future<bool> clearWithParameters(ClearParameters parameters) async =>
      await super.clearWithParameters(parameters) && await _save();
}

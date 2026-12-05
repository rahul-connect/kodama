import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../features/settings/data/keys_store.dart';
import 'api/engine_api.dart';
import 'api/models.dart';
import 'engine/runtime.dart' show appSupportDir;

/// M7d "Uninstall Kodama…": everything Kodama put on this computer and in the user's GPU accounts, listed first,
/// removed after the user agrees. Dubbed videos (the output folder) are never removed.
/// Windows' uninstaller runs the same code headless: `Kodama.exe --uninstall` (tool/windows/kodama.iss).
class UninstallItem {
  const UninstallItem(this.id, this.label, {this.path, this.bytes, this.optional = false, this.note});

  final String id;
  final String label;
  final String? path;
  final int? bytes;

  /// The user may keep it (e.g. a speech model other apps can use too).
  final bool optional;
  final String? note;
}

class Uninstaller {
  Uninstaller({required this.keys, required this.prefs, this.api, String? support, String? home})
    : support = support ?? appSupportDir(),
      home = home ?? Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';

  final KeysStore keys;
  final SharedPreferences prefs;

  /// The running engine (for the Kaggle copy and the Colab sign-in); null when it is not running.
  final EngineApi? api;
  final String support;
  final String home;

  String get _models => p.join(home, '.cache', 'dubpoc');

  /// The speech-to-text model downloads (Hugging Face cache) that Kodama uses.
  List<String> get _whisper => [
    for (final name in const [
      'models--mlx-community--whisper-large-v3-turbo',
      'models--Systran--faster-whisper-large-v3',
    ])
      p.join(home, '.cache', 'huggingface', 'hub', name),
  ];

  Future<List<UninstallItem>> plan() async {
    final out = <UninstallItem>[
      UninstallItem(
        'app_data',
        'Kodama\'s tools, jobs, saved voices, logs and settings',
        path: support,
        bytes: await dirSize(support),
      ),
      const UninstallItem(
        'keys',
        'Your API keys in the Keychain',
        note: 'Gemini, Groq, OpenAI, Anthropic, OpenRouter, server and Kaggle keys stored by Kodama.',
      ),
      UninstallItem('models', 'Downloaded helper models', path: _models, bytes: await dirSize(_models)),
    ];
    var whisper = 0;
    for (final w in _whisper) {
      whisper += await dirSize(w);
    }
    if (whisper > 0) {
      out.add(
        UninstallItem(
          'whisper',
          'The speech-recognition model',
          bytes: whisper,
          optional: true,
          note: 'Other apps that use the same model would download it again.',
        ),
      );
    }
    if (api != null) {
      try {
        final g = await api!.gpuSettings();
        final k = g.envCache['kaggle'];
        if (k != null && (k.bytes ?? 0) > 0) {
          out.add(UninstallItem('kaggle_cache', 'The stored GPU setup copy in your Kaggle account', bytes: k.bytes));
        }
      } on ApiError {
        // engine busy or older: nothing to list
      }
      try {
        final s = await api!.colabSignInState();
        if (s.state == 'signed_in') {
          out.add(
            UninstallItem(
              'colab',
              'The Colab sign-in on this computer',
              note: s.account == null ? null : 'Signed in as ${s.account}.',
            ),
          );
        }
      } on ApiError {
        // unknown: the sign-in goes with Kodama's tools anyway
      }
    }
    return out;
  }

  /// Removes the chosen items. The engine must be told first (Kaggle, Colab), then stopped by the caller
  /// ([stopEngine]) before the folders go. Never throws: what could not be removed is returned in plain words.
  Future<List<String>> run(Set<String> ids, {Future<void> Function()? stopEngine}) async {
    final failed = <String>[];
    if (api != null) {
      if (ids.contains('kaggle_cache')) {
        try {
          await api!.deleteEnvCache('kaggle');
          // the engine deletes the notebook in the background: wait for it (at most a minute) before it stops
          for (var i = 0; i < 60; i++) {
            final g = await api!.gpuSettings();
            if (g.envCache['kaggle']?.status != 'deleting') break;
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        } on ApiError catch (e) {
          failed.add('The Kaggle copy: ${e.message}');
        }
      }
      if (ids.contains('colab')) {
        try {
          await api!.colabSignOut();
        } on ApiError catch (e) {
          failed.add('The Colab sign-in: ${e.message}');
        }
      }
    }
    await stopEngine?.call();
    if (ids.contains('keys')) await keys.deleteAll();
    Future<void> rm(String path, String what) async {
      try {
        final link = Link(path);
        if (link.existsSync() && FileSystemEntity.isLinkSync(path)) {
          link.deleteSync();
        } else if (Directory(path).existsSync()) {
          await Directory(path).delete(recursive: true);
        }
      } catch (_) {
        failed.add('$what ($path)');
      }
    }

    if (ids.contains('app_data')) {
      await rm(support, 'Kodama\'s folder');
      // the link M7a left at the old name
      await rm(p.join(p.dirname(support), 'AIDubStudio'), 'An old link');
      await prefs.clear();
    }
    if (ids.contains('models')) await rm(_models, 'The helper models');
    if (ids.contains('whisper')) {
      for (final w in _whisper) {
        await rm(w, 'The speech model');
      }
    }
    return failed;
  }
}

Future<int> dirSize(String path) async {
  final d = Directory(path);
  if (!d.existsSync()) return 0;
  var n = 0;
  try {
    await for (final e in d.list(recursive: true, followLinks: false)) {
      if (e is File) n += await e.length().catchError((_) => 0);
    }
  } catch (_) {}
  return n;
}

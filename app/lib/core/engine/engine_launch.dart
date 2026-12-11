import 'dart:io';

import 'package:path/path.dart' as p;

import 'runtime.dart';

/// How to start the engine.
/// - Dev mode: `uv run engine serve` in the repo root (the folder with `engine/pyproject.toml`); both paths can be
///   set in Settings, empty = found automatically.
/// - Release (M7b): no repo found and the app bundles the engine → the runtime installed in `<app-support>/runtime`
///   ([RuntimePaths]): `<venv>/bin/engine serve`.
class EngineLaunch {
  const EngineLaunch({required this.engineDir, required this.uv, this.runtime});

  final String? engineDir; // the repo root (uv workspace)
  final String? uv;
  final RuntimePaths? runtime; // the bundled engine of a release build

  List<String> get args => const ['run', 'engine', 'serve'];

  /// A GUI app gets a bare PATH; the engine needs ffmpeg and the Colab/Kaggle CLIs (uv tools).
  static Map<String, String> environment() {
    if (Platform.isWindows) {
      final local = Platform.environment['USERPROFILE'] ?? '';
      return {'PATH': ['$local\\.local\\bin', Platform.environment['PATH'] ?? ''].join(';')};
    }
    final home = Platform.environment['HOME'] ?? '';
    final extra = ['$home/.local/bin', '/opt/homebrew/bin', '/usr/local/bin', '$home/.cargo/bin'];
    final path = Platform.environment['PATH'] ?? '/usr/bin:/bin:/usr/sbin:/sbin';
    return {'PATH': [...extra, path].join(':')};
  }

  static String? findUv([String? configured]) {
    if (configured != null && configured.trim().isNotEmpty) {
      return File(configured.trim()).existsSync() ? configured.trim() : null;
    }
    if (Platform.isWindows) {
      final home = Platform.environment['USERPROFILE'] ?? '';
      for (final c in ['$home\\.local\\bin\\uv.exe', '$home\\.cargo\\bin\\uv.exe']) {
        if (File(c).existsSync()) return c;
      }
      return null;
    }
    final home = Platform.environment['HOME'] ?? '';
    for (final c in ['$home/.local/bin/uv', '$home/.cargo/bin/uv', '/opt/homebrew/bin/uv', '/usr/local/bin/uv']) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  static bool isEngineDir(String dir) =>
      File(p.join(dir, 'engine', 'pyproject.toml')).existsSync() && File(p.join(dir, 'pyproject.toml')).existsSync();

  /// Configured folder, else `$KODAMA_ENGINE_DIR`, else walk up from the app and the working dir.
  static String? findEngineDir([String? configured]) {
    if (configured != null && configured.trim().isNotEmpty) {
      return isEngineDir(configured.trim()) ? configured.trim() : null;
    }
    final env = Platform.environment['KODAMA_ENGINE_DIR'];
    if (env != null && isEngineDir(env)) return env;
    // Baked in by tool/install_dev_app.sh (--dart-define): an app in ~/Applications can't walk up to the repo.
    const built = String.fromEnvironment('KODAMA_ENGINE_DIR');
    if (built.isNotEmpty && isEngineDir(built)) return built;
    for (final start in [p.dirname(Platform.resolvedExecutable), Directory.current.path]) {
      var d = start;
      for (var i = 0; i < 12; i++) {
        if (isEngineDir(d)) return d;
        final up = p.dirname(d);
        if (up == d) break;
        d = up;
      }
    }
    return null;
  }

  /// `<app-data>/engine.json`, written by the engine (docs/API.md "Start, find, stop").
  /// M7a: the folder is "Kodama" (the engine moves the old "AIDubStudio" folder there on its first start);
  /// an engine of the old build that is still running writes to the old name, so that one is adopted too.
  static File stateFile() {
    final home = Platform.environment['KODAMA_HOME'];
    if (home != null && home.isNotEmpty) return File(p.join(home, 'engine.json'));
    if (!Platform.isMacOS) return File(p.join(appSupportDir(), 'engine.json'));
    final base = p.join(Platform.environment['HOME'] ?? '', 'Library', 'Application Support');
    final f = File(p.join(base, 'Kodama', 'engine.json'));
    final old = File(p.join(base, 'AIDubStudio', 'engine.json'));
    return !f.existsSync() && FileSystemEntity.typeSync(p.join(base, 'AIDubStudio'), followLinks: false) ==
                FileSystemEntityType.directory &&
            old.existsSync()
        ? old
        : f;
  }
}

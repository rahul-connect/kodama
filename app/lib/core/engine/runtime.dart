import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../app_version.dart';

/// Where Kodama keeps its own files: `~/Library/Application Support/Kodama` (macOS), `%APPDATA%\Kodama` (Windows).
/// The engine uses the same folder (engine/src/kodama_engine/core/appdata.py); `$KODAMA_HOME` overrides both.
String appSupportDir() {
  final env = Platform.environment;
  final home = env['KODAMA_HOME'];
  if (home != null && home.isNotEmpty) return home;
  if (Platform.isWindows) return p.join(env['APPDATA'] ?? p.join(env['USERPROFILE'] ?? 'C:\\', 'AppData', 'Roaming'), 'Kodama');
  return p.join(env['HOME'] ?? '', 'Library', 'Application Support', 'Kodama');
}

/// The engine of a release build (M7b). The app ships the engine's source and uv; on first run (after the user
/// agrees in the setup wizard) it installs Python and the engine's packages into `<app-support>/runtime`, and
/// again whenever the app version or the bundled engine changes.
///
/// `<app bundle>`: macOS `Kodama.app/Contents/Resources/{engine,bin/uv}`, Windows `<install dir>\{engine,bin\uv.exe}`.
/// `<app-support>/runtime`: `engine/` (a copy of the source; the venv installs it from here), `python/`, `venv/`,
/// `bin/` (ffmpeg, ffprobe, the Colab and Kaggle CLIs), `tools/`, `cache/`, `version.json`, `install.log`.
class RuntimePaths {
  RuntimePaths({required this.bundle, required this.support});

  /// The bundled engine of this app, or null for a dev build (no bundle: the repo is used).
  static RuntimePaths? bundled() {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final bundle = Platform.isMacOS ? p.normalize(p.join(exeDir, '..', 'Resources')) : exeDir;
    if (!File(p.join(bundle, 'engine', 'pyproject.toml')).existsSync()) return null;
    return RuntimePaths(bundle: bundle, support: appSupportDir());
  }

  final String bundle;
  final String support;

  static String get _exe => Platform.isWindows ? '.exe' : '';

  String get uv => p.join(bundle, 'bin', 'uv$_exe');
  String get bundledEngine => p.join(bundle, 'engine');
  String get root => p.join(support, 'runtime');
  String get engineSrc => p.join(root, 'engine'); // the uv workspace root (pyproject.toml + engine/)
  String get venv => p.join(root, 'venv');
  String get bin => p.join(root, 'bin');
  String get dataRoot => p.join(support, 'data'); // input/ work/ output/ glossary/ settings/ of this user
  File get versionFile => File(p.join(root, 'version.json'));
  File get logFile => File(p.join(root, 'install.log'));

  String get python => Platform.isWindows ? p.join(venv, 'Scripts', 'python.exe') : p.join(venv, 'bin', 'python');
  String get engineExe => Platform.isWindows ? p.join(venv, 'Scripts', 'engine.exe') : p.join(venv, 'bin', 'engine');

  /// What this app would install: its version + the bundled engine's build stamp (written by the build script).
  Map<String, String> get wanted {
    final f = File(p.join(bundledEngine, 'BUILD'));
    return {'app': appVersion, 'build': f.existsSync() ? f.readAsStringSync().trim() : ''};
  }

  Map<String, dynamic>? get installedVersion {
    try {
      return (jsonDecode(versionFile.readAsStringSync()) as Map).cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  /// The installed version is this app's.
  bool get _current {
    final v = installedVersion;
    return v != null && v['app'] == wanted['app'] && v['build'] == wanted['build'];
  }

  /// Settings → Advanced: what Kodama's tools are and whether each is installed (with the version).
  List<(String, String)> toolsStatus() {
    String have(String path) => File(path).existsSync() ? 'installed' : 'not installed';
    final v = installedVersion;
    final build = (v?['build'] as String?) ?? '';
    return [
      ('Python ${RuntimeInstaller.pythonVersion}', have(python)),
      ('Kodama engine', v == null || !File(engineExe).existsSync()
          ? 'not installed'
          : 'version ${v['app']}${build.isEmpty ? '' : ' (build $build)'}'),
      ('ffmpeg and ffprobe', ['ffmpeg', 'ffprobe'].every((x) => File(p.join(bin, '$x$_exe')).existsSync())
          ? 'installed'
          : 'not installed'),
      ('Colab and Kaggle tools', ['colab', 'kaggle'].every((x) => File(p.join(bin, '$x$_exe')).existsSync())
          ? 'installed'
          : 'not installed (only needed for that GPU)'),
    ];
  }

  /// M7d self-check: what is missing or broken in an installed runtime, in plain words (empty: fine, or nothing
  /// installed yet).
  List<String> problems() {
    final out = <String>[];
    if (installedVersion == null) {
      if (Directory(venv).existsSync()) out.add('The record of what is installed is damaged.');
      return out;
    }
    if (!File(python).existsSync()) out.add('Python is missing.');
    if (!File(engineExe).existsSync()) out.add('Kodama\'s engine is missing.');
    for (final tool in ['ffmpeg', 'ffprobe']) {
      if (!File(p.join(bin, '$tool$_exe')).existsSync()) out.add('The video tool $tool is missing.');
    }
    return out;
  }

  /// Installed and matching this app, and nothing missing.
  bool get ready => _current && problems().isEmpty;

  /// Installed for this version but something is missing or damaged: Repair (asks first).
  bool get broken => !ready && (_current || (installedVersion == null && problems().isNotEmpty));

  /// Installed by an earlier version of the app (an update installs over it without asking again).
  bool get outdated => !ready && !broken && installedVersion != null;

  /// The engine's environment: its own tools first on PATH, the user's data folder, the uv tools folder.
  Map<String, String> environment() {
    final sep = Platform.isWindows ? ';' : ':';
    final path = Platform.environment['PATH'] ?? (Platform.isWindows ? '' : '/usr/bin:/bin:/usr/sbin:/sbin');
    return {
      'PATH': [bin, if (!Platform.isWindows) ...['/opt/homebrew/bin', '/usr/local/bin'], path].join(sep),
      'KODAMA_DATA_ROOT': dataRoot,
      'KODAMA_TOOLS_BIN': bin,
      'PYTHONUNBUFFERED': '1',
    };
  }

  Map<String, String> uvEnvironment() => {
        'UV_PYTHON_INSTALL_DIR': p.join(root, 'python'),
        'UV_PYTHON_PREFERENCE': 'only-managed', // never the system's Python
        'UV_CACHE_DIR': p.join(root, 'cache'),
        'UV_PROJECT_ENVIRONMENT': venv,
        'UV_TOOL_DIR': p.join(root, 'tools'),
        'UV_TOOL_BIN_DIR': bin,
        'UV_NO_CONFIG': '1',
      };
}

/// One step of the install, for the progress shown in the wizard.
class InstallProgress {
  const InstallProgress(this.step, this.label, {this.detail = '', this.fraction});

  static const steps = 5;
  final int step; // 1..steps
  final String label;
  final String detail; // the last line of the tool's output
  final double? fraction; // known only for downloads

  /// The whole install, 0..1 (steps weighted by how long they usually take).
  double get overall {
    const weight = [0.04, 0.12, 0.62, 0.12, 0.10];
    final before = weight.take(step - 1).fold<double>(0, (a, b) => a + b);
    return (before + weight[step - 1] * (fraction ?? 0.5)).clamp(0, 1);
  }
}

class InstallError implements Exception {
  const InstallError(this.message, this.action, {this.details = ''});

  final String message;
  final String action;

  /// The technical reason (shown only behind Details), e.g. the URL and HTTP status of a refused download.
  final String details;

  @override
  String toString() => message;
}

/// Installs or updates the runtime. Each step can run again safely (an interrupted install just starts over).
class RuntimeInstaller {
  RuntimeInstaller(this.paths, {this.run = _run});

  final RuntimePaths paths;

  /// Runs one command, calling `line` for every output line; returns the exit code. Replaceable in tests.
  final Future<int> Function(String exe, List<String> args, String cwd, Map<String, String> env, void Function(String) line)
      run;

  static const pythonVersion = '3.12';

  static Future<int> _run(
      String exe, List<String> args, String cwd, Map<String, String> env, void Function(String) line) async {
    final proc = await Process.start(exe, args, workingDirectory: cwd, environment: env);
    final out = proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(line);
    final err = proc.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(line);
    final code = await proc.exitCode;
    await out.cancel();
    await err.cancel();
    return code;
  }

  Stream<InstallProgress> install() async* {
    final ctl = StreamController<InstallProgress>();
    unawaited(_install(ctl).then((_) => ctl.close(), onError: (Object e, StackTrace s) {
      ctl.addError(e, s);
      ctl.close();
    }));
    yield* ctl.stream;
  }

  Future<void> _install(StreamController<InstallProgress> out) async {
    Directory(paths.root).createSync(recursive: true);
    Directory(paths.dataRoot).createSync(recursive: true);
    final log = paths.logFile.openWrite(mode: FileMode.write);
    log.writeln('Kodama $appVersion: installing the engine runtime (${DateTime.now().toIso8601String()})');
    try {
      // 1. The engine's source, fresh from the app (an update replaces the old copy).
      out.add(const InstallProgress(1, 'Copying Kodama\'s engine'));
      final src = Directory(paths.engineSrc);
      if (src.existsSync()) src.deleteSync(recursive: true);
      await copyDir(Directory(paths.bundledEngine), src);

      final env = {...Platform.environment, ...paths.uvEnvironment()};
      Future<void> step(int n, String label, List<String> args, {bool optional = false, String? exe}) async {
        var last = '';
        String? said; // a plain-words failure from runtime_setup ({"ok": false, "message": ..., "details": ...})
        var saidDetails = '';
        out.add(InstallProgress(n, label));
        log.writeln('\$ ${[exe ?? 'uv', ...args].join(' ')}');
        final code = await run(exe ?? paths.uv, args, paths.engineSrc, env, (l) {
          log.writeln(l);
          final t = l.trim();
          if (t.isEmpty) return;
          last = t;
          var detail = t;
          if (t.startsWith('{')) {
            detail = '';
            try {
              final j = jsonDecode(t) as Map;
              if (j['ok'] == false) {
                said = '${j['message']}';
                saidDetails = '${j['details'] ?? ''}';
              }
              // a source that did not work: "Couldn't download ffmpeg (the server refused). Kodama will try another source."
              if (j['notice'] is String) detail = j['notice'] as String;
            } catch (_) {}
          }
          out.add(InstallProgress(n, label, detail: detail, fraction: _fraction(t)));
        });
        if (code != 0 && !optional) {
          throw InstallError(said ?? '$label did not finish.',
              last.contains('network') || last.contains('connect') || last.contains('dns')
                  ? 'Check your internet connection, then press Try again.'
                  : 'Press Try again. If it happens again, Show log has the details.',
              details: saidDetails);
        }
      }

      // 2. Python (uv's own build, into the runtime folder; the system's Python is never used or changed).
      await step(2, 'Downloading Python', ['python', 'install', pythonVersion]);
      // 3. The engine's packages, exactly as locked (uv.lock).
      await step(3, 'Installing speech and audio tools (the longest step)',
          ['sync', '--frozen', '--no-dev', '--python', pythonVersion]);
      // 4. ffmpeg + ffprobe for this platform (pinned, checksum-checked: kodama_engine.runtime_setup).
      await step(4, 'Downloading ffmpeg (video tools)', ['-m', 'kodama_engine.runtime_setup', 'ffmpeg', paths.bin],
          exe: paths.python);
      // 5. The Colab and Kaggle command-line tools (optional: Manual always works without them). M7d: an installed
      //    tool is kept as it is (no --force): the Colab sign-in lives in a Keychain item that macOS ties to the
      //    tool's own Python, and a reinstalled Python would make macOS ask about it again after every update.
      await step(5, 'Installing the Colab and Kaggle tools', ['tool', 'install', 'google-colab-cli'], optional: true);
      await step(5, 'Installing the Colab and Kaggle tools', ['tool', 'install', 'kaggle>=1.8', '--with', 'six'],
          optional: true);

      paths.versionFile.writeAsStringSync(jsonEncode({...paths.wanted, 'installed': DateTime.now().toIso8601String()}));
      log.writeln('done');
    } finally {
      await log.close();
    }
  }

  /// A download line of runtime_setup ({"done": n, "total": m}) → 0..1.
  static double? _fraction(String line) {
    if (!line.startsWith('{')) return null;
    try {
      final j = jsonDecode(line) as Map;
      if (j['ok'] == false) return null;
      final total = (j['total'] as num?) ?? 0;
      return total > 0 ? ((j['done'] as num) / total).clamp(0, 1).toDouble() : null;
    } catch (_) {
      return null;
    }
  }
}

Future<void> copyDir(Directory from, Directory to) async {
  to.createSync(recursive: true);
  await for (final e in from.list(recursive: true, followLinks: false)) {
    final rel = p.relative(e.path, from: from.path);
    if (rel.split(p.separator).any((s) => s == '__pycache__' || s == '.venv')) continue;
    final dest = p.join(to.path, rel);
    if (e is Directory) {
      Directory(dest).createSync(recursive: true);
    } else if (e is File) {
      Directory(p.dirname(dest)).createSync(recursive: true);
      await e.copy(dest);
    }
  }
}

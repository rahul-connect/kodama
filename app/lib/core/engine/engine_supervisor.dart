import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import '../api/engine_api.dart';
import 'engine_launch.dart';
import 'runtime.dart';

/// `needsInstall`: a release build whose runtime is not installed yet (the setup wizard asks first);
/// `installing`: installing or updating it ([EngineStatus.progress]).
/// `needsRepair` (M7d): the runtime of this version is installed but something is missing or damaged; the
/// library shows what and a Repair button (nothing is downloaded before the user presses it).
enum EnginePhase {
  starting, running, restarting, failed, stopping, stopped, needsInstall, installing, needsRepair;

  /// The engine is on its way up (the library may say "The engine is starting…").
  bool get isStarting => this == EnginePhase.starting || this == EnginePhase.restarting;
}

class EngineStatus {
  const EngineStatus(this.phase, {this.connection, this.message = '', this.action, this.detail, this.progress});

  final EnginePhase phase;
  final EngineConnection? connection;
  final String message;
  final String? action; // a plain sentence: what the user can do
  final String? detail; // last lines of the engine's output, for "could not start"
  final InstallProgress? progress; // while installing

  bool get isRunning => phase == EnginePhase.running && connection != null;
}

/// Starts the engine as a child process (or adopts one that is already running), finds its port
/// and token, health-checks it every few seconds, restarts it if it dies, and stops it on quit.
class EngineSupervisor {
  EngineSupervisor({
    required this.launch,
    this.previousPid,
    this.rememberPid,
    this.healthEvery = const Duration(seconds: 10),
    this.startTimeout = const Duration(minutes: 3),
    RuntimeInstaller Function(RuntimePaths)? installer,
  }) : installer = installer ?? RuntimeInstaller.new;

  /// Installs the runtime of a release build; replaceable in tests.
  final RuntimeInstaller Function(RuntimePaths) installer;

  final EngineLaunch Function() launch;
  final int? previousPid; // the engine pid this app started last time (to stop an orphan on quit)
  final void Function(int? pid)? rememberPid;
  final Duration healthEvery;
  final Duration startTimeout;

  final _status = StreamController<EngineStatus>.broadcast();
  EngineStatus _current = const EngineStatus(EnginePhase.stopped, message: 'Not started');
  Process? _proc;
  bool _owned = false; // stop it on quit
  bool _stopping = false;
  Timer? _watchdog;
  int _healthFails = 0;
  final List<DateTime> _crashes = [];
  final List<String> _tail = [];
  Future<void>? _starting;

  Stream<EngineStatus> get status => _status.stream;
  EngineStatus get current => _current;

  void _set(EngineStatus s) {
    _current = s;
    if (!_status.isClosed) _status.add(s);
  }

  Future<void> start() => _starting ??= _start().whenComplete(() => _starting = null);

  Future<void> _start() async {
    _stopping = false;
    _set(EngineStatus(_current.phase == EnginePhase.restarting ? EnginePhase.restarting : EnginePhase.starting,
        message: 'Starting the engine…'));

    // 1. An engine that is already running (e.g. the app was restarted): use it.
    final existing = await _readStateFile();
    if (existing != null && await _healthy(existing)) {
      _owned = existing.pid != null && existing.pid == previousPid;
      return _up(existing);
    }

    // 2. Start one. A release build (no repo, a bundled engine): the installed runtime.
    final l = launch();
    final dir = EngineLaunch.findEngineDir(l.engineDir);
    final rt = dir == null ? l.runtime : null;
    if (rt != null) {
      if (!rt.ready) {
        if (rt.broken) {
          return _set(EngineStatus(EnginePhase.needsRepair,
              message: 'Some of Kodama\'s tools are missing or damaged.',
              action: 'Press Repair. It downloads them again into Kodama\'s own folder; your videos, jobs and keys stay.',
              detail: rt.problems().join('\n')));
        }
        // A new app version updates its runtime by itself; the first install waits for the user (setup wizard).
        if (!rt.outdated) {
          return _set(const EngineStatus(EnginePhase.needsInstall,
              message: 'Kodama needs to finish setting up.',
              action: 'Open the setup and press Install. It downloads Python, the speech tools and ffmpeg (under 1 GB).'));
        }
        if (!await _install(rt, update: true)) return;
      }
      return _spawn(rt.engineExe, const ['serve'], rt.engineSrc, rt.environment(),
          'Press Restart engine. If it happens again, press Install again in Settings → Advanced.');
    }
    final uv = EngineLaunch.findUv(l.uv);
    if (uv == null) {
      return _fail('uv was not found.',
          'Install uv (docs.astral.sh/uv) or set its path in Settings → Engine, then press Restart engine.');
    }
    if (dir == null) {
      return _fail('The engine folder was not found.',
          'Set the engine folder (the repo root with engine/pyproject.toml) in Settings → Engine, then press Restart engine.');
    }
    return _spawn(uv, l.args, dir, EngineLaunch.environment(), 'Check the uv path in Settings → Engine.');
  }

  /// Install (or update) the runtime of a release build, with progress in the status. True when it worked.
  Future<bool> _install(RuntimePaths rt, {bool update = false}) async {
    final what = update ? 'Updating Kodama\'s engine' : 'Installing Kodama\'s engine';
    try {
      await for (final p in installer(rt).install()) {
        _set(EngineStatus(EnginePhase.installing, message: '$what: ${p.label}…', detail: p.detail, progress: p));
      }
      return true;
    } on InstallError catch (e) {
      _fail(e.message, e.action, details: e.details);
    } catch (e) {
      _fail('$what did not finish: $e', 'Press Try again. If it happens again, Show log has the details.');
    }
    return false;
  }

  /// The user agreed to install the runtime (setup wizard, or Try again): install, then start the engine.
  Future<void> install() async {
    final rt = launch().runtime;
    if (rt == null || _current.phase == EnginePhase.installing) return;
    _stopping = false;
    if (await _install(rt)) await start();
  }

  /// Settings → Advanced: install the runtime again from scratch (e.g. a tool went missing).
  Future<void> reinstall() async {
    final rt = launch().runtime;
    if (rt == null) return;
    await stop();
    if (rt.versionFile.existsSync()) rt.versionFile.deleteSync();
    await install();
  }

  Future<void> _spawn(String exe, List<String> args, String dir, Map<String, String> env, String startAction) async {
    final spawned = DateTime.now();
    _tail.clear();
    final Process proc;
    try {
      proc = await Process.start(exe, args, workingDirectory: dir, environment: env);
    } on ProcessException catch (e) {
      return _fail('The engine could not be started: ${e.message}', startAction);
    }
    _proc = proc;
    _owned = true;
    final found = Completer<EngineConnection>();
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      _keep(line);
      try {
        final j = jsonDecode(line);
        if (j is Map && j['port'] != null && j['token'] != null && !found.isCompleted) {
          found.complete(EngineConnection.fromJson(j.cast<String, dynamic>()));
        }
      } catch (_) {}
    });
    proc.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(_keep);
    unawaited(proc.exitCode.then((code) => _onExit(proc, code)));

    // The engine prints its port + token and writes the same to engine.json: take whichever comes first.
    final poll = Timer.periodic(const Duration(milliseconds: 300), (_) async {
      final f = EngineLaunch.stateFile();
      if (found.isCompleted || !f.existsSync() || f.lastModifiedSync().isBefore(spawned)) return;
      final c = await _readStateFile();
      if (c != null && !found.isCompleted) found.complete(c);
    });
    try {
      final conn = await Future.any([
        found.future,
        proc.exitCode.then<EngineConnection>((c) => throw _EarlyExit(c)),
      ]).timeout(startTimeout);
      poll.cancel();
      for (var i = 0; i < 20; i++) {
        if (await _healthy(conn)) return _up(conn);
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      return _fail('The engine started but does not answer.', 'Press Restart engine.');
    } on _EarlyExit catch (e) {
      poll.cancel();
      _keep('(exit code ${e.code})');
      return _fail('The engine could not start.',
          'Press Restart engine. If it happens again, check Settings → Engine; the details are below.');
    } on TimeoutException {
      poll.cancel();
      proc.kill();
      return _fail('The engine did not start within ${startTimeout.inMinutes} minutes.',
          'Press Restart engine. If it happens again, the details are below.');
    }
  }

  void _keep(String line) {
    _tail.add(line);
    if (_tail.length > 30) _tail.removeAt(0);
  }

  void _up(EngineConnection c) {
    if (_owned) rememberPid?.call(c.pid);
    _healthFails = 0;
    _set(EngineStatus(EnginePhase.running, connection: c, message: 'Engine running'));
    _watchdog?.cancel();
    _watchdog = Timer.periodic(healthEvery, (_) => _check());
  }

  void _fail(String message, String action, {String details = ''}) {
    _watchdog?.cancel();
    _set(EngineStatus(EnginePhase.failed, message: message, action: action,
        detail: details.isNotEmpty ? details : _tail.join('\n')));
  }

  Future<void> _check() async {
    final c = _current.connection;
    if (c == null || _stopping || _current.phase != EnginePhase.running) return;
    if (await _healthy(c)) {
      _healthFails = 0;
      return;
    }
    if (++_healthFails >= 3) await _crashed('stopped answering');
  }

  void _onExit(Process proc, int code) {
    if (!identical(proc, _proc)) return;
    _proc = null;
    if (_stopping || _current.phase != EnginePhase.running) return; // start failures are handled in _start
    _keep('(exit code $code)');
    _crashed('exit code $code');
  }

  /// M7a: a crash restarts the engine once by itself; a second one within [crashWindow] asks the user.
  static const crashWindow = Duration(minutes: 10);

  Future<void> _crashed(String why) async {
    _watchdog?.cancel();
    _keep('(the engine stopped: $why)');
    final now = DateTime.now();
    _crashes
      ..add(now)
      ..removeWhere((t) => now.difference(t) > crashWindow);
    _proc?.kill();
    _proc = null;
    if (_crashes.length > 1) {
      return _fail('Kodama\'s engine stopped unexpectedly again.',
          'Press Restart engine. Dubs running on a GPU go on and are picked up again.');
    }
    _set(const EngineStatus(EnginePhase.restarting, message: 'Kodama\'s engine stopped unexpectedly. Restarting it…'));
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!_stopping) await start();
  }

  /// Stop the engine if this app started it (Restart engine, or quitting the app).
  Future<void> stop() async {
    _stopping = true;
    _watchdog?.cancel();
    final c = _current.connection;
    final proc = _proc;
    if (!_owned) {
      _set(const EngineStatus(EnginePhase.stopped, message: 'Stopped'));
      return;
    }
    _set(EngineStatus(EnginePhase.stopping, connection: c, message: 'Stopping the engine…'));
    if (c != null) {
      try {
        await HttpEngineApi(c).shutdown().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    // Local steps are paused cleanly by the engine (it may wait for a step to stop); then signals.
    if (!await _gone(proc, c?.pid, const Duration(seconds: 20))) {
      if (Platform.isWindows) {
        // No signals on Windows: end the engine and the steps it started (the whole tree), so nothing is orphaned.
        final pid = c?.pid ?? proc?.pid;
        if (pid != null) await Process.run('taskkill', ['/PID', '$pid', '/T', '/F']);
      } else {
        if (c?.pid != null) Process.killPid(c!.pid!, ProcessSignal.sigterm);
        proc?.kill(ProcessSignal.sigterm);
        if (!await _gone(proc, c?.pid, const Duration(seconds: 5))) {
          if (c?.pid != null) Process.killPid(c!.pid!, ProcessSignal.sigkill);
          proc?.kill(ProcessSignal.sigkill);
        }
      }
    }
    _proc = null;
    rememberPid?.call(null);
    _set(const EngineStatus(EnginePhase.stopped, message: 'Stopped'));
  }

  Future<void> restart() async {
    await stop();
    _crashes.clear();
    await start();
  }

  Future<bool> _gone(Process? proc, int? pid, Duration within) async {
    final end = DateTime.now().add(within);
    while (DateTime.now().isBefore(end)) {
      final procDone = proc == null || _proc == null || !identical(proc, _proc);
      final pidDone = pid == null || !(await _alive(pid));
      if (procDone && pidDone) return true;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return false;
  }

  static Future<bool> _alive(int pid) async {
    if (Platform.isWindows) {
      final r = await Process.run('tasklist', ['/FI', 'PID eq $pid', '/NH']);
      return '${r.stdout}'.contains(' $pid ');
    }
    return (await Process.run('kill', ['-0', '$pid'])).exitCode == 0;
  }

  static Future<EngineConnection?> _readStateFile() async {
    try {
      final f = EngineLaunch.stateFile();
      if (!f.existsSync()) return null;
      final j = jsonDecode(await f.readAsString());
      return j is Map ? EngineConnection.fromJson(j.cast<String, dynamic>()) : null;
    } catch (_) {
      return null;
    }
  }

  /// `GET /v1/keys` is cheap (no hardware scan, no provider calls).
  static Future<bool> _healthy(EngineConnection c) async {
    try {
      final dio = Dio(BaseOptions(
          connectTimeout: const Duration(seconds: 2),
          receiveTimeout: const Duration(seconds: 3),
          headers: {'Authorization': 'Bearer ${c.token}'}));
      final r = await dio.get<dynamic>('${c.baseUrl}/keys');
      return r.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  void dispose() {
    _watchdog?.cancel();
    _status.close();
  }
}

class _EarlyExit implements Exception {
  _EarlyExit(this.code);
  final int code;
}

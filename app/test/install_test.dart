import 'dart:convert';
import 'dart:io';

import 'package:kodama/app/window.dart';
import 'package:kodama/core/app_version.dart';
import 'package:kodama/core/engine/engine_supervisor.dart';
import 'package:kodama/core/engine/runtime.dart';
import 'package:kodama/core/platform/hardware.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:path/path.dart' as p;

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle, text;
import 'setup_and_settings_test.dart' show pumpWizard;

HardwareFacts mac(ComputerKind k, String os, {double ram = 16, double disk = 80}) =>
    HardwareFacts(kind: k, osName: 'macOS', osVersion: os, chip: 'X', ramGb: ram, freeDiskGb: disk);

List<CheckLevel> levels(HardwareFacts f) => assess(f).map((c) => c.level).toList();

void main() {
  group('hardware check in plain words', () {
    test('Apple silicon needs macOS 13.5', () {
      expect(levels(mac(ComputerKind.appleSilicon, '14.2')), everyElement(CheckLevel.ok));
      expect(levels(mac(ComputerKind.appleSilicon, '13.5')), everyElement(CheckLevel.ok));
      final old = assess(mac(ComputerKind.appleSilicon, '13.4.1'));
      expect(old.where((c) => c.level == CheckLevel.blocker).single.text, contains('macOS 13.5 (Ventura) or later'));
    });

    test('Intel Macs need macOS 12 and are told the slow step', () {
      final ok = assess(mac(ComputerKind.intelMac, '12.7'));
      expect(ok.any((c) => c.level == CheckLevel.blocker), isFalse);
      expect(ok.firstWhere((c) => c.label == 'System').text, contains('slower'));
      expect(levels(mac(ComputerKind.intelMac, '10.15.7')), contains(CheckLevel.blocker));
    });

    test('Windows 10 1809 or later; memory and disk', () {
      const win = HardwareFacts(
          kind: ComputerKind.windows, osName: 'Windows', osVersion: '10.0.22631', ramGb: 15.8, freeDiskGb: 120);
      final c = assess(win);
      expect(c.first.text, startsWith('Windows 11 (build 22631)'));
      expect(c.firstWhere((x) => x.label == 'System').text, contains('experimental'));
      expect(c.firstWhere((x) => x.label == 'Memory').text, '16 GB');
      const oldWin = HardwareFacts(kind: ComputerKind.windows, osName: 'Windows', osVersion: '10.0.17134', ramGb: 4);
      final o = assess(oldWin);
      expect(o.first.level, CheckLevel.blocker);
      expect(o.firstWhere((x) => x.label == 'Memory').text, contains('needs 8 GB'));
      expect(assess(mac(ComputerKind.appleSilicon, '15.0', disk: 6)).last.text, contains('about 10 GB'));
      expect(levels(mac(ComputerKind.appleSilicon, '15.0', disk: 6)).last, CheckLevel.blocker);
    });
  });

  group('first run of a release build', () {
    testWidgets('the wizard asks before installing', (tester) async {
      await tester.binding.setSurfaceSize(AppWindow.minSize);
      await pumpWizard(
          tester, await fakeScope(api: FakeEngineApi([]), status: const EngineStatus(EnginePhase.needsInstall)));
      expect(find.byKey(const Key('runtime-install-go')), findsOneWidget);
      expect(find.textContaining('nothing else on your Mac is changed'), findsOneWidget);
      expect(text(tester, 'scan-Mac'), contains('Apple silicon'));
    });

    testWidgets('while installing: the step, a progress bar and the last line', (tester) async {
      await tester.binding.setSurfaceSize(AppWindow.minSize);
      await pumpWizard(
          tester,
          await fakeScope(
              api: FakeEngineApi([]),
              status: const EngineStatus(EnginePhase.installing,
                  message: 'Installing Kodama\'s engine: Downloading Python…',
                  progress: InstallProgress(2, 'Downloading Python', detail: 'Installed Python 3.12.11'))));
      expect(find.byKey(const Key('runtime-install-go')), findsNothing);
      expect(text(tester, 'runtime-step'), 'Installing Kodama\'s engine: Downloading Python…');
      expect(text(tester, 'runtime-detail'), 'Step 2 of 5 · Installed Python 3.12.11');
      expect(find.byKey(const Key('runtime-bar')), findsOneWidget);
    });

    testWidgets('a blocker (too old a system) offers no install and keeps Continue off', (tester) async {
      await tester.binding.setSurfaceSize(AppWindow.minSize);
      await pumpWizard(
          tester,
          await fakeScope(
              api: FakeEngineApi([]),
              status: const EngineStatus(EnginePhase.needsInstall),
              hardware: mac(ComputerKind.appleSilicon, '12.6')));
      await settle(tester);
      expect(find.byKey(const Key('runtime-install-go')), findsNothing);
      expect(text(tester, 'scan-System'), contains('Software Update'));
    });
  });

  testWidgets('a failed install shows plain words; the technical reason only behind Details', (tester) async {
    await tester.binding.setSurfaceSize(AppWindow.minSize);
    await pumpWizard(
        tester,
        await fakeScope(
            api: FakeEngineApi([]),
            status: const EngineStatus(EnginePhase.failed,
                message: "Couldn't download ffmpeg (the video tools) from any source.",
                action: 'Check your internet connection, then press Try again.',
                detail: 'GitHub: the server refused (HTTP Error 403: Forbidden)')));
    await settle(tester);
    expect(find.textContaining("Couldn't download ffmpeg"), findsWidgets);
    expect(find.textContaining('HTTP Error 403'), findsNothing);
    await tester.tap(find.byKey(const Key('engine-details')).first);
    await settle(tester);
    expect(find.textContaining('HTTP Error 403'), findsWidgets);
  });

  group('RuntimeInstaller', () {
    late Directory tmp;
    late RuntimePaths paths;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('kodama-rt');
      final bundle = Directory(p.join(tmp.path, 'Resources'))..createSync();
      Directory(p.join(bundle.path, 'engine', 'engine', 'src', 'kodama_engine', '__pycache__')).createSync(recursive: true);
      File(p.join(bundle.path, 'engine', 'pyproject.toml')).writeAsStringSync('[project]');
      File(p.join(bundle.path, 'engine', 'engine', 'src', 'kodama_engine', 'x.py')).writeAsStringSync('x = 1');
      File(p.join(bundle.path, 'engine', 'BUILD')).writeAsStringSync('abc123');
      paths = RuntimePaths(bundle: bundle.path, support: p.join(tmp.path, 'Kodama'));
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('installs step by step, stamps the version, and is ready', () async {
      final calls = <String>[];
      final inst = RuntimeInstaller(paths, run: (exe, args, cwd, env, line) async {
        calls.add('${p.basename(exe)} ${args.join(' ')}');
        expect(cwd, paths.engineSrc);
        expect(env['UV_PROJECT_ENVIRONMENT'], paths.venv);
        expect(env['UV_PYTHON_PREFERENCE'], 'only-managed');
        if (args.contains('ffmpeg')) {
          line(jsonEncode({'step': 'ffmpeg', 'done': 50, 'total': 100}));
          line(jsonEncode({'ok': true}));
          fakeFfmpeg(paths);
        }
        if (args.first == 'sync') fakeVenv(paths);
        return 0;
      });
      final steps = await inst.install().toList();
      expect(calls, [
        'uv python install 3.12',
        'uv sync --frozen --no-dev --python 3.12',
        'python -m kodama_engine.runtime_setup ffmpeg ${paths.bin}',
        'uv tool install google-colab-cli',
        'uv tool install kaggle>=1.8 --with six',
      ]);
      expect(steps.map((s) => s.step).toSet(), {1, 2, 3, 4, 5});
      expect(steps.firstWhere((s) => s.fraction == 0.5).step, 4); // the ffmpeg download reports a fraction
      expect(File(p.join(paths.engineSrc, 'engine', 'src', 'kodama_engine', 'x.py')).existsSync(), isTrue);
      expect(Directory(p.join(paths.engineSrc, 'engine', 'src', 'kodama_engine', '__pycache__')).existsSync(), isFalse);
      expect(paths.installedVersion?['app'], appVersion);
      expect(paths.installedVersion?['build'], 'abc123');
      expect(paths.ready, isTrue);
      // a new build of the app: outdated (updated without asking again), not "never installed"
      File(p.join(paths.bundledEngine, 'BUILD')).writeAsStringSync('def456');
      expect(paths.ready, isFalse);
      expect(paths.outdated, isTrue);
      expect(paths.environment()['KODAMA_DATA_ROOT'], paths.dataRoot);
      expect(paths.environment()['PATH'], startsWith(paths.bin));
    });

    test('a failed step says what happened in plain words; the Colab tools are optional', () async {
      final inst = RuntimeInstaller(paths, run: (exe, args, cwd, env, line) async {
        if (args.contains('ffmpeg')) {
          line(jsonEncode({'ok': false, 'message': 'The ffmpeg download did not match its checksum (ffmpeg.zip). Try again.'}));
          return 1;
        }
        return 0;
      });
      await expectLater(
          inst.install().drain<void>(),
          throwsA(isA<InstallError>()
              .having((e) => e.message, 'message', contains('checksum'))
              .having((e) => e.action, 'action', contains('Try again'))));
      expect(paths.ready, isFalse);
      expect(paths.logFile.readAsStringSync(), contains('runtime_setup ffmpeg'));

      final tools = RuntimeInstaller(paths, run: (exe, args, cwd, env, line) async {
        if (args.first == 'sync') fakeVenv(paths);
        if (args.contains('ffmpeg')) fakeFfmpeg(paths);
        return args.first == 'tool' ? 1 : 0;
      });
      await tools.install().drain<void>();
      expect(paths.ready, isTrue);
    });

    test('v1.0.1: a refused ffmpeg source is a plain notice; the technical reason stays behind Details', () async {
      final steps = <InstallProgress>[];
      final inst = RuntimeInstaller(paths, run: (exe, args, cwd, env, line) async {
        if (args.first == 'sync') fakeVenv(paths);
        if (args.contains('ffmpeg')) {
          line(jsonEncode({
            'step': 'ffmpeg',
            'notice': "Couldn't download ffmpeg (the server refused). Kodama will try another source.",
            'details': 'https://example.invalid/ffmpeg.gz: HTTP Error 403: Forbidden',
          }));
          line(jsonEncode({
            'ok': false,
            'message': "Couldn't download ffmpeg (the video tools) from any source. Check your internet connection, "
                'then press Try again.',
            'details': 'GitHub: the server refused (HTTP Error 403: Forbidden)',
          }));
          return 1;
        }
        return 0;
      });
      await expectLater(
          inst.install().handleError((Object e) => throw e).forEach(steps.add),
          throwsA(isA<InstallError>()
              .having((e) => e.message, 'message', allOf(contains("Couldn't download ffmpeg"), isNot(contains('HTTP'))))
              .having((e) => e.details, 'details', contains('403'))));
      expect(steps.map((s) => s.detail), contains("Couldn't download ffmpeg (the server refused). Kodama will try another source."));
      expect(steps.map((s) => s.detail).where((d) => d.contains('HTTP')), isEmpty);
    });
  });
}

void fakeVenv(RuntimePaths paths) {
  File(paths.engineExe).createSync(recursive: true);
  File(paths.python).createSync(recursive: true);
}

void fakeFfmpeg(RuntimePaths paths) {
  for (final t in ['ffmpeg', 'ffprobe']) {
    File(p.join(paths.bin, Platform.isWindows ? '$t.exe' : t)).createSync(recursive: true);
  }
}

import 'dart:io';
import 'review_helpers.dart' show pickMenu;

import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/engine/engine_supervisor.dart';
import 'package:kodama/core/engine/runtime.dart';
import 'package:kodama/core/permissions/permissions.dart';
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/core/ui/brand.dart';
import 'package:kodama/core/uninstall.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:kodama/features/settings/data/keys_store.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:kodama/features/settings/presentation/uninstall_sheet.dart';
import 'package:kodama/features/shell/engine_banner.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle, text;

const minSize = Size(1000, 680);

/// A screen at the minimum window size (scrolls); fails on any overflow.
Future<void> pumpAt(WidgetTester tester, Widget child, List<Override> scope, {Size size = minSize}) async {
  await tester.binding.setSurfaceSize(size);
  await tester.pumpWidget(
    ProviderScope(
      retry: (_, _) => null,
      overrides: scope,
      child: MacosApp(home: MacosWindow(child: child), debugShowCheckedModeBanner: false),
    ),
  );
  await settle(tester);
}

String warn(WidgetTester tester, String key) => tester.widget<WarningLine>(find.byKey(Key(key))).text;

Future<void> scrollTo(WidgetTester tester, String key) async {
  await tester.ensureVisible(find.byKey(Key(key)));
  await settle(tester);
}

/// The uninstall list without measuring folders.
class FixedPlan extends Uninstaller {
  FixedPlan({required super.keys, required super.prefs, super.support, super.home});

  @override
  Future<List<UninstallItem>> plan() async => const [
    UninstallItem('app_data', 'Kodama\'s tools, jobs, saved voices, logs and settings', bytes: 2000000000),
    UninstallItem('keys', 'Your API keys in the Keychain'),
  ];
}

/// A Keychain that refuses (the user pressed Deny).
class DenyingKeys extends FakeKeysStore {
  int reads = 0;

  @override
  Future<Map<String, String?>> readAll() async {
    reads++;
    if (denied != null) return {for (final n in KeysStore.names) n: null};
    throw denied = KeychainDenied.from(
      PlatformException(code: 'Unexpected security result code', message: 'Code: -128'),
    );
  }
}

void main() {
  // ------------------------------------------------------------------ language models
  testWidgets('Settings → Language models at 1000×680: order, limits, own key, local server, quality note', (
    tester,
  ) async {
    final api = FakeEngineApi([])
      ..local = const [
        LocalServer(id: 'ollama', name: 'Ollama', url: 'http://127.0.0.1:11434/v1', models: ['qwen3:8b']),
      ];
    api.llmConfigured = {'gemini', 'openrouter'};
    final keys = FakeKeysStore();
    await pumpAt(tester, const SettingsView(initialTab: 1), await fakeScope(api: api, keys: keys));
    expect(find.byKey(const Key('llm-section')), findsOneWidget);
    expect(find.byKey(const Key('llm-none')), findsNothing); // Gemini is set up
    expect(text(tester, 'llm-limits-gemini'), contains('250 a day'));
    // set-up providers in order, 1st / 2nd; Groq (no key) is not ticked: it waits under "Add another provider"
    expect(find.descendant(of: find.byKey(const Key('llm-role-gemini')), matching: find.text('1st')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('llm-role-openrouter')), matching: find.text('2nd')), findsOneWidget);
    expect(find.byKey(const Key('llm-row-groq')), findsNothing);
    expect(find.byKey(const Key('llm-row-anthropic')), findsNothing);
    // add Groq: paste the key, Test → saved in the Keychain (explained first), Groq becomes 3rd
    await scrollTo(tester, 'llm-add-groq');
    await tester.tap(find.byKey(const Key('llm-add-groq')));
    await settle(tester);
    await tester.enterText(find.byKey(const Key('key-groq')), 'gsk-bad');
    api.tests['groq'] = const ProviderTest(id: 'groq', ok: false, message: 'The key was refused.');
    await scrollTo(tester, 'test-groq');
    await tester.tap(find.byKey(const Key('test-groq')));
    await settle(tester);
    expect(keys.values['groq'], isNull); // a failing key is not saved
    api.tests.remove('groq');
    await tester.tap(find.byKey(const Key('test-groq')));
    await settle(tester);
    if (find.byKey(const Key('explain-keychain-ok')).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(const Key('explain-keychain-ok')));
      await settle(tester);
    }
    expect(keys.values['groq'], 'gsk-bad');
    api.llmConfigured.add('groq');
    await tester.drag(find.byType(ListView).first, const Offset(0, 4000)); // back to the top of the lazy list
    await settle(tester);
    // move OpenRouter up: it passes Gemini
    await scrollTo(tester, 'llm-up-openrouter');
    await tester.tap(find.byKey(const Key('llm-up-openrouter')));
    await settle(tester);
    expect(api.llmOrder.first, 'openrouter');
    // switch Gemini off
    await scrollTo(tester, 'llm-on-gemini');
    await tester.tap(find.byKey(const Key('llm-on-gemini')));
    await settle(tester);
    expect(api.llmOrder, isNot(contains('gemini')));
    // a local server: "Use it" adds it at the end (a cloud model stays first) with a quality note
    await scrollTo(tester, 'use-local-ollama');
    await tester.tap(find.byKey(const Key('use-local-ollama')));
    await settle(tester);
    expect(api.llmOrder.last, 'custom');
    expect(api.customUrl, 'http://127.0.0.1:11434/v1');
    expect(api.customModel, 'qwen3:8b');
    expect(find.byKey(const Key('llm-quality-custom')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no language model and no GPU: the library explains what to set up; subtitles need the model too', (
    tester,
  ) async {
    final api = FakeEngineApi([])..llmConfigured = {};
    api.sources['/Users/me/Videos/ep1.mkv'] = sourceJson(canSubtitle: true);
    final scope = await fakeScope(
      api: api,
      desktop: FakeDesktop(picked: ['/Users/me/Videos/ep1.mkv']),
      prefs: {'gpu_order': <String>[]},
    );
    await pumpAt(tester, const QueueView(), scope);
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    expect(warn(tester, 'setup-blocker'),
        'Finish setup to dub: a language model key and a GPU account are missing.');
    expect(tester.widget<MacosWindow>(find.byType(MacosWindow)), isNotNull);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(api.calls, isNot(contains('create')));
    // v1.0.3: subtitles only needs no GPU, but a language model writes them
    await pickMenu(tester, 'mode-0', 'subs');
    expect(warn(tester, 'setup-blocker'), contains('Add a language model key first'));
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(api.calls, isNot(contains('create')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a GPU but no language model: says so', (tester) async {
    final api = FakeEngineApi([])..llmConfigured = {};
    final scope = await fakeScope(
      api: api,
      desktop: FakeDesktop(picked: ['/Users/me/Videos/ep1.mkv']),
    );
    await pumpAt(tester, const QueueView(), scope);
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    expect(warn(tester, 'setup-blocker'), contains('language model'));
  });

  testWidgets('Settings: every GPU provider can be switched off, with a note', (tester) async {
    final scope = await fakeScope(
      api: FakeEngineApi([]),
      prefs: {
        'gpu_order': ['manual'],
      },
    );
    await pumpAt(tester, const SettingsView(initialTab: 1), scope, size: const Size(1100, 4000));
    await tester.tap(find.byKey(const Key('gpu-on-manual')));
    await settle(tester);
    expect(find.byKey(const Key('gpu-none')), findsOneWidget);
  });

  // ------------------------------------------------------------------ permissions
  testWidgets('Keychain: explained before the first save (after a working Test), once; a refusal shows Try again and never loops', (
    tester,
  ) async {
    final keys = FakeKeysStore();
    final api = FakeEngineApi([]);
    await pumpAt(
      tester,
      const SettingsView(initialTab: 1),
      await fakeScope(api: api, keys: keys),
      size: const Size(1100, 4000),
    );
    await tester.enterText(find.byKey(const Key('key-gemini')), 'AIza-1');
    await tester.tap(find.byKey(const Key('test-gemini')));
    await settle(tester);
    expect(find.byKey(const Key('explain-keychain')), findsOneWidget);
    expect(
      find.textContaining('the same secure place your passwords live'),
      Platform.isMacOS ? findsOneWidget : findsNothing,
    );
    await tester.tap(find.byKey(const Key('explain-keychain-later')));
    await settle(tester);
    expect(keys.values, isEmpty); // "Not now": nothing stored, nothing asked
    await tester.tap(find.byKey(const Key('test-gemini')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('explain-keychain-ok')));
    await settle(tester);
    expect(keys.values['gemini'], 'AIza-1');
    // the second time: no screen
    await tester.enterText(find.byKey(const Key('key-gemini')), 'AIza-2');
    await tester.tap(find.byKey(const Key('test-gemini')));
    await settle(tester);
    expect(find.byKey(const Key('explain-keychain')), findsNothing);
    expect(keys.values['gemini'], 'AIza-2');
  });

  testWidgets('Keychain refused: calm notice with steps; reads again only after Try again', (tester) async {
    final keys = DenyingKeys();
    await pumpAt(
      tester,
      const SettingsView(initialTab: 1),
      await fakeScope(api: FakeEngineApi([]), keys: keys),
      size: const Size(1100, 4000),
    );
    expect(find.byKey(const Key('keychain-denied')), findsOneWidget);
    if (Platform.isMacOS) expect(find.byKey(const Key('keychain-steps')), findsOneWidget);
    final reads = keys.reads;
    await settle(tester);
    await settle(tester);
    expect(keys.reads, reads); // no loop
    await tester.tap(find.byKey(const Key('keychain-retry')));
    await settle(tester);
    expect(keys.reads, reads + 1);
  });

  testWidgets('after an update of an ad-hoc build, Kodama says macOS will ask once, then reads', (tester) async {
    final keys = DenyingKeys();
    final scope = await fakeScope(
      api: FakeEngineApi([]),
      keys: keys,
      prefs: {'keys_saved': true, 'keychain_build': 'old'},
      identity: const BuildIdentity(adHoc: true, build: 'new'),
    );
    await pumpAt(tester, const SettingsView(initialTab: 1), scope, size: const Size(1100, 4000));
    expect(find.byKey(const Key('keychain-explain')), findsOneWidget);
    expect(keys.reads, 0); // nothing read before the user agrees
    await tester.tap(find.byKey(const Key('keychain-continue')));
    await settle(tester);
    expect(keys.reads, 1);
    final sp = await SharedPreferences.getInstance();
    expect(sp.getString('keychain_build'), 'new');
  });

  testWidgets('a stable signature: no note after an update', (tester) async {
    final keys = FakeKeysStore();
    final scope = await fakeScope(
      api: FakeEngineApi([]),
      keys: keys,
      prefs: {'keys_saved': true, 'keychain_build': 'old'},
      identity: const BuildIdentity(adHoc: false, build: 'new'),
    );
    await pumpAt(tester, const QueueView(), scope);
    expect(find.byKey(const Key('keychain-explain')), findsNothing);
  });

  test('protected folders: Desktop, Documents, Downloads and external drives', () {
    expect(isProtectedPath('/Users/me/Desktop/a.mkv', home: '/Users/me'), isTrue);
    expect(isProtectedPath('/Users/me/Downloads/x/a.mkv', home: '/Users/me'), isTrue);
    expect(isProtectedPath('/Volumes/Disk/a.mkv', home: '/Users/me'), isTrue);
    expect(isProtectedPath('/Users/me/Movies/a.mkv', home: '/Users/me'), isFalse);
  });

  testWidgets('Colab sign-in: explained once before the browser opens', (tester) async {
    final desktop = FakeDesktop();
    final scope = await fakeScope(
      api: FakeEngineApi([]),
      desktop: desktop,
      prefs: {
        'perm_explained': ['colabSignIn'],
      },
    );
    await pumpAt(tester, const SettingsView(initialTab: 1), scope, size: const Size(1100, 4000));
    await tester.tap(find.byKey(const Key('colab-signin')));
    await settle(tester);
    expect(find.byKey(const Key('explain-colabSignIn')), findsNothing); // explained before: straight on
    expect(desktop.calls, ['url https://accounts.google.com/o/x']);
  });

  // ------------------------------------------------------------------ self-repair
  testWidgets('the engine self-check finds a broken part: Repair asks, then fixes it', (tester) async {
    final api = FakeEngineApi([])
      ..healthInfo = const HealthInfo(
        ok: false,
        problems: [
          HealthProblem(
            id: 'vad_model',
            message: 'The speech-detection model is broken.',
            action: 'Press Repair.',
            repair: 'engine',
          ),
        ],
      );
    await pumpAt(tester, const QueueView(), await fakeScope(api: api));
    expect(find.byKey(const Key('repair-notice')), findsOneWidget);
    await tester.tap(find.byKey(const Key('repair')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('confirm-repair')));
    await settle(tester);
    expect(api.repaired, [
      ['vad_model'],
    ]);
    expect(find.byKey(const Key('repair-notice')), findsNothing);
  });

  testWidgets('a broken runtime: the banner lists what is missing and offers Repair', (tester) async {
    const s = EngineStatus(
      EnginePhase.needsRepair,
      message: 'Some of Kodama\'s tools are missing or damaged.',
      action: 'Press Repair.',
      detail: 'The video tool ffmpeg is missing.',
    );
    await pumpAt(tester, const EngineBanner(), await fakeScope(api: FakeEngineApi([]), status: s));
    expect(find.byKey(const Key('runtime-repair-title')), findsOneWidget);
    expect(find.text('The video tool ffmpeg is missing.'), findsOneWidget);
    expect(find.byKey(const Key('runtime-repair-go')), findsOneWidget);
  });

  test('runtime self-check: a deleted tool makes an installed runtime "broken" (Repair), not "outdated"', () {
    final tmp = Directory.systemTemp.createTempSync('kodama-rt');
    try {
      final bundle = Directory(p.join(tmp.path, 'bundle'))..createSync();
      Directory(p.join(bundle.path, 'engine')).createSync();
      File(p.join(bundle.path, 'engine', 'BUILD')).writeAsStringSync('b');
      final rt = RuntimePaths(bundle: bundle.path, support: p.join(tmp.path, 'Kodama'));
      expect(rt.problems(), isEmpty);
      expect(rt.broken, isFalse); // never installed: the wizard asks to install
      File(rt.engineExe).createSync(recursive: true);
      File(rt.python).createSync(recursive: true);
      for (final t in ['ffmpeg', 'ffprobe']) {
        File(p.join(rt.bin, Platform.isWindows ? '$t.exe' : t)).createSync(recursive: true);
      }
      rt.versionFile.writeAsStringSync('{"app": "${rt.wanted['app']}", "build": "b"}');
      expect(rt.ready, isTrue);
      File(p.join(rt.bin, Platform.isWindows ? 'ffprobe.exe' : 'ffprobe')).deleteSync();
      expect(rt.ready, isFalse);
      expect(rt.broken, isTrue);
      expect(rt.outdated, isFalse);
      expect(rt.problems(), ['The video tool ffprobe is missing.']);
      rt.versionFile.writeAsStringSync('{broken');
      expect(rt.broken, isTrue); // a damaged record next to an installed venv
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  // ------------------------------------------------------------------ uninstall
  test('Uninstaller: lists what goes, removes it, keeps the dubbed videos', () async {
    final tmp = Directory.systemTemp.createTempSync('kodama-un');
    try {
      final support = p.join(tmp.path, 'Application Support', 'Kodama');
      File(p.join(support, 'runtime', 'venv', 'x')).createSync(recursive: true);
      File(p.join(support, 'jobs.db')).writeAsBytesSync(List.filled(1000, 1));
      File(p.join(tmp.path, 'home', '.cache', 'kodama', 'models', 'silero_vad.onnx')).createSync(recursive: true);
      final movies = File(p.join(tmp.path, 'home', 'Movies', 'Kodama', 'ep [EN dub].mkv'))..createSync(recursive: true);
      SharedPreferences.setMockInitialValues({'output_dir': '/x', 'setup_done': true});
      final prefs = await SharedPreferences.getInstance();
      final keys = FakeKeysStore()..values['gemini'] = 'g';
      final api = FakeEngineApi([])
        ..gpu = const GpuSettings(envCache: {'kaggle': EnvCache(status: 'on', bytes: 4000000)});
      final u = Uninstaller(keys: keys, prefs: prefs, api: api, support: support, home: p.join(tmp.path, 'home'));
      final plan = await u.plan();
      expect(plan.map((i) => i.id), containsAll(['app_data', 'keys', 'models', 'kaggle_cache']));
      expect(plan.firstWhere((i) => i.id == 'app_data').bytes, 1000);
      var stopped = false;
      final failed = await u.run(plan.map((i) => i.id).toSet(), stopEngine: () async => stopped = true);
      expect(failed, isEmpty);
      expect(stopped, isTrue);
      expect(api.calls, contains('env cache kaggle delete'));
      expect(Directory(support).existsSync(), isFalse);
      expect(Directory(p.join(tmp.path, 'home', '.cache', 'kodama')).existsSync(), isFalse);
      expect(keys.deleted, isTrue);
      expect(prefs.getKeys(), isEmpty);
      expect(movies.existsSync(), isTrue);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  testWidgets('Settings → Advanced → Uninstall Kodama…: the list, then quit', (tester) async {
    var quit = false;
    final scope = await fakeScope(api: FakeEngineApi([]));
    final tmp = Directory.systemTemp.createTempSync('kodama-un2');
    addTearDown(() => tmp.deleteSync(recursive: true));
    await pumpAt(tester, const SettingsView(), [
      ...scope,
      quitAppProvider.overrideWithValue(() => quit = true),
      uninstallerProvider.overrideWith(
        (ref) => FixedPlan(
          keys: ref.read(keysStoreProvider),
          prefs: ref.read(sharedPrefsProvider),
          support: tmp.path,
          home: tmp.path,
        ),
      ),
    ], size: const Size(1100, 4000));
    await tester.tap(find.byKey(const Key('advanced')));
    await settle(tester);
    await scrollTo(tester, 'uninstall');
    await tester.tap(find.byKey(const Key('uninstall')));
    await settle(tester);
    expect(find.text('Uninstall Kodama'), findsOneWidget);
    expect(find.byKey(const Key('uninstall-keys')), findsOneWidget);
    await tester.tap(find.byKey(const Key('uninstall-cancel')));
    await settle(tester);
    expect(quit, isFalse);
  });

  testWidgets('v1.0.1: Uninstall and quit starts the helper that moves Kodama.app to the Trash, then quits',
      (tester) async {
    var quit = false;
    final started = <List<String>>[];
    final scope = await fakeScope(api: FakeEngineApi([]));
    final tmp = Directory.systemTemp.createTempSync('kodama-un3');
    addTearDown(() => tmp.deleteSync(recursive: true));
    await pumpAt(tester, const SettingsView(), [
      ...scope,
      quitAppProvider.overrideWithValue(() => quit = true),
      selfRemoverProvider.overrideWithValue(SelfRemover(
          executable: '/Applications/Kodama.app/Contents/MacOS/Kodama',
          mac: true,
          start: (exe, args) async => started.add([exe, ...args]))),
      uninstallerProvider.overrideWith(
        (ref) => FixedPlan(
          keys: ref.read(keysStoreProvider),
          prefs: ref.read(sharedPrefsProvider),
          support: p.join(tmp.path, 'support'),
          home: tmp.path,
        ),
      ),
    ], size: const Size(1100, 4000));
    await tester.tap(find.byKey(const Key('advanced')));
    await settle(tester);
    await scrollTo(tester, 'uninstall');
    await tester.tap(find.byKey(const Key('uninstall')));
    await settle(tester);
    if (Platform.isMacOS) expect(find.textContaining('moves Kodama itself to the Trash'), findsOneWidget);
    await tester.tap(find.byKey(const Key('uninstall-go')));
    await settle(tester);
    expect(started.single.take(2), ['/bin/sh', '-c']);
    expect(started.single.skip(5), ['/Applications/Kodama.app', isNotEmpty]); // pid, app, dubbed-videos folder
    expect(started.single[4], '$pid');
    expect(quit, isTrue);
  });

  test('v1.0.1: only an installed Kodama.app moves itself to the Trash', () {
    SelfRemover at(String exe, {bool mac = true}) => SelfRemover(executable: exe, mac: mac, start: (_, _) async {});
    expect(at('/Applications/Kodama.app/Contents/MacOS/Kodama').bundle, '/Applications/Kodama.app');
    expect(at('/Users/me/Applications/Kodama.app/Contents/MacOS/Kodama').bundle, '/Users/me/Applications/Kodama.app');
    expect(at('/Users/me/Downloads/Kodama.app/Contents/MacOS/Kodama').bundle, '/Users/me/Downloads/Kodama.app');
    // a development build is never moved, nor anything on Windows (its own uninstaller removes the app)
    expect(at('/repo/app/build/macos/Build/Products/Debug/Kodama.app/Contents/MacOS/Kodama').bundle, isNull);
    expect(at('C:\\Program Files\\Kodama\\Kodama.exe', mac: false).bundle, isNull);
    expect(SelfRemover.helper, allOf(contains('trashItemAtURL'), contains('Kodama is uninstalled'), contains('kill -0')));
  });
}

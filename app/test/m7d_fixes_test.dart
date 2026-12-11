// M7d fixes: clean job titles, a finished job whose file is missing (Show log, Locate file…), the one-time move of
// the old output folder, the engine status dot, Settings tabs at 1000×680, developer fields only in dev builds.
import 'package:kodama/core/api/engine_api.dart' show EngineConnection;
import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/engine/engine_supervisor.dart';
import 'package:kodama/core/engine/runtime.dart';
import 'package:kodama/core/platform/words.dart';
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/core/prefs/output_move.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:kodama/features/shell/engine_banner.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';
import 'm7d_test.dart' show pumpAt;
import 'queue_screen_test.dart' show fakeScope, settle, text;

void main() {
  test('clean titles from release file names', () {
    expect(cleanTitle('[Trix] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6]'), 'Grand Blue · S01E01');
    expect(cleanTitle('[SubsPlease] Frieren - 05 (1080p) [A1B2C3D4]'), 'Frieren · Episode 5');
    expect(cleanTitle('Show.Name.S02E10.1080p.WEB-DL.x264-GRP'), 'Show Name · S02E10'); // the group goes too
    expect(cleanTitle('Tomb Raider King S01E12 Tomb Raider King 1080p CR WEB-DL KOR MSubs-ToonsHub'),
        'Tomb Raider King · S01E12');
    expect(cleanTitle('Tomb.Raider.King.S01E12.1080p.CR.WEB-DL.AAC2.0.H.264.KOR.MSubs-ToonsHub'),
        'Tomb Raider King · S01E12');
    expect(cleanTitle('Solo.Leveling.S02E03.REPACK.1080p.AMZN.WEB-DL.DDP2.0.H.264-VARYG'), 'Solo Leveling · S02E03');
    expect(cleanTitle('Black Clover S01E05 The Boy Who Was Cursed 1080p'), 'Black Clover · S01E05 · The Boy Who Was Cursed');
    expect(cleanTitle('Spider-Man'), 'Spider-Man'); // no release tags: a dash stays
    expect(cleanTitle('Hajime_no_Ippo_S03E02'), 'Hajime no Ippo · S03E02');
    expect(cleanTitle('Hajime_no_Ippo_sample'), 'Hajime no Ippo sample');
    expect(cleanTitle('My Holiday (2019)'), 'My Holiday (2019)'); // a year is not a tag
    expect(cleanTitle('進撃の巨人 第1話 [1080p]'), '進撃の巨人 第1話');
    expect(cleanTitle('[Group] [ABCDEF12]'), isNotEmpty);
    final j = Job.fromJson(jobJson('j1', 'done',
        file: '/Users/me/Downloads/[Trix] Grand Blue Dreaming S01/[Trix] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6].mkv',
        options: {'full': false, 'start': '3:01', 'duration': 83.0}));
    expect(j.title, 'Grand Blue · S01E01 · 3:01–4:24');
    expect(j.fileName, '[Trix] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6].mkv');
    expect([1, 2, 3, 4, 11, 12, 13, 21, 22].map(ordinal), ['1st', '2nd', '3rd', '4th', '11th', '12th', '13th', '21st', '22nd']);
  });

  testWidgets('a finished job whose file is missing: orange badge, plain line, Show log, Locate file… (1000×680)', (
    tester,
  ) async {
    const out = '/Users/me/Movies/Kodama/Ep 1 [EN dub].mkv';
    final api = FakeEngineApi([
      jobJson('j_gone', 'done', output: out, file: '/v/[Trix] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6].mkv')
        ..['output_exists'] = false,
      jobJson('j_none', 'done', file: '/v/Ep 2.mkv'), // "Done" without a file (the old bug)
      jobJson('j_ok', 'done', output: out, file: '/v/Ep 3.mkv')..['output_exists'] = true,
    ]);
    final desktop = FakeDesktop();
    await pumpAt(tester, const QueueView(), await fakeScope(api: api, desktop: desktop));
    expect(text(tester, 'title-j_gone'), 'Grand Blue · S01E01');
    for (final id in ['j_gone', 'j_none']) {
      expect(find.byKey(Key('missing-$id')), findsOneWidget);
      expect(find.byKey(Key('locate-$id')), findsOneWidget);
      expect(find.byKey(Key('log-$id')), findsOneWidget);
      expect(find.byKey(Key('review-$id')), findsNothing);
    }
    expect(find.text('File missing'), findsNWidgets(2));
    expect(find.byKey(const Key('missing-j_ok')), findsNothing);
    expect(find.byKey(const Key('review-j_ok')), findsOneWidget);

    await tester.tap(find.byKey(const Key('locate-j_gone')));
    await settle(tester);
    expect(api.calls, contains('locate j_gone ${desktop.dub}'));
    expect(find.byKey(const Key('missing-j_gone')), findsNothing);
    expect(find.byKey(const Key('review-j_gone')), findsOneWidget);
    await tester.tap(find.byKey(const Key('log-j_none')));
    await settle(tester);
    expect(api.calls, contains('log j_none'));
    expect(tester.takeException(), isNull);
  });

  group('the old output folder moves once', () {
    Future<(FakeEngineApi, ProviderContainer)> start(Map<String, Object> prefs) async {
      final api = FakeEngineApi([])..movedFiles = 3;
      final c = ProviderContainer(overrides: await fakeScope(api: api, prefs: prefs));
      addTearDown(c.dispose);
      return (api, c);
    }

    test('default folder: moved, the job paths follow, never again', () async {
      final (api, c) = await start({});
      expect(await c.read(outputMoveProvider.future), 3);
      expect(api.outputMoves, [(oldOutputDir(), defaultOutputDir())]);
      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(outputsMovedPref), isTrue);
      c.invalidate(outputMoveProvider);
      expect(await c.read(outputMoveProvider.future), isNull);
      expect(api.outputMoves, hasLength(1));
    });

    test('a saved old default becomes the Kodama folder', () async {
      final (api, c) = await start({'output_dir': oldOutputDir()});
      await c.read(outputMoveProvider.future);
      expect(api.outputMoves, hasLength(1));
      expect(c.read(prefsProvider).outputDir, defaultOutputDir());
    });

    test('a folder the user chose is left alone', () async {
      final (api, c) = await start({'output_dir': '/Volumes/Media/Dubs'});
      expect(await c.read(outputMoveProvider.future), isNull);
      expect(api.outputMoves, isEmpty);
      expect(c.read(prefsProvider).outputDir, '/Volumes/Media/Dubs');
    });
  });

  for (final (phase, label, restart) in [
    (EnginePhase.running, 'Engine running', false),
    (EnginePhase.starting, 'Engine starting…', false),
    (EnginePhase.failed, 'Engine stopped', true),
  ]) {
    testWidgets('engine dot: $label', (tester) async {
      final status = phase == EnginePhase.running
          ? const EngineStatus(EnginePhase.running, connection: EngineConnection(port: 1, token: 't'))
          : EngineStatus(phase, message: 'x');
      await pumpAt(tester, const EngineStatusLine(), await fakeScope(api: FakeEngineApi([]), status: status));
      expect(text(tester, 'engine-status'), label);
      expect(find.byKey(const Key('engine-restart')), restart ? findsOneWidget : findsNothing);
      final dot = tester.widget<Container>(find.descendant(of: find.byKey(const Key('engine-dot')), matching: find.byType(Container)).first);
      final color = (dot.decoration! as BoxDecoration).color;
      // the same light colours as the system ones (Brand tokens; dark has lighter tints)
      expect(color?.toARGB32(), switch (phase) {
        EnginePhase.running => CupertinoColors.systemGreen.color.toARGB32(),
        EnginePhase.starting => CupertinoColors.systemOrange.color.toARGB32(),
        _ => CupertinoColors.systemRed.color.toARGB32(),
      });
      expect(find.byWidgetPredicate((w) => w.runtimeType.toString() == 'MacosTooltip' &&
          (w as dynamic).message == EngineStatusDot.hover), findsOneWidget);
    });
  }

  testWidgets('Settings tabs at 1000×680; a release build hides the development fields', (tester) async {
    final api = demoApi();
    final scope = await fakeScope(
        api: api, runtime: RuntimePaths(bundle: '/Applications/Kodama.app/Contents/Resources', support: '/tmp/k'));
    await pumpAt(tester, const SettingsView(), scope);
    for (final k in ['tab-general', 'tab-ai', 'tab-storage', 'advanced']) {
      await tester.tap(find.byKey(Key(k)));
      await settle(tester);
      expect(tester.takeException(), isNull, reason: k);
    }
    // Advanced in a release build: engine status + uninstall, no engine folder / uv / port
    expect(find.text('Engine'), findsOneWidget);
    expect(find.text('Engine folder'), findsNothing);
    expect(find.text('Port'), findsNothing);
    expect(find.byKey(const Key('save-engine')), findsNothing);
    await tester.tap(find.byKey(const Key('tab-storage')));
    await settle(tester);
    expect(find.text('Dubbed videos in the engine folder'), findsNothing);
  });
}

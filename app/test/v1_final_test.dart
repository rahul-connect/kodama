import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kodama/app/router.dart' show rootNavigatorKey;
import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/ui/brand.dart';
import 'package:go_router/go_router.dart';
import 'package:kodama/features/about/about_screen.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:kodama/core/engine/runtime.dart';
import 'dart:io';
import 'package:kodama/features/queue/application/queue_controller.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:kodama/features/shell/background_controller.dart';
import 'package:kodama/features/shell/choice_banner.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'quick_fix_test.dart' show fixLine, tapKey;
import 'review_helpers.dart' show tab;
import 'review_screen_test.dart' show pumpReview;
import 'watch_review_test.dart' show pump;
import 'm7d_test.dart' show pumpAt;
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle, text;
import 'setup_and_settings_test.dart' show pumpWizard, next;

/// Final v1 fixes (one group per item).
void main() {
  group('2. setup wizard', () {
    testWidgets('graphics limitation is info, not a tick; free models show Gemini + Groq; Not rated yet',
        (tester) async {
      final api = FakeEngineApi([]);
      await pumpWizard(tester, await fakeScope(api: api));
      final icon = tester.widget<MacosIcon>(find.byKey(const Key('scan-icon-Graphics')));
      expect(icon.icon, CupertinoIcons.info_circle);
      expect(tester.widget<MacosIcon>(find.byKey(const Key('scan-icon-Memory'))).icon, CupertinoIcons.checkmark_alt);
      await next(tester);
      await next(tester);
      expect(find.byKey(const Key('llm-row-gemini')), findsOneWidget);
      expect(find.byKey(const Key('llm-row-groq')), findsOneWidget);
      for (final id in ['openai', 'anthropic', 'openrouter']) {
        expect(find.byKey(Key('llm-row-$id')), findsNothing, reason: id);
        expect(find.byKey(Key('llm-add-$id')), findsOneWidget, reason: id);
      }
      expect(find.textContaining('quality?'), findsNothing);
      await tester.tap(find.byKey(const Key('llm-add-openrouter')));
      await settle(tester);
      expect(find.byKey(const Key('llm-row-openrouter')), findsOneWidget);
      expect(find.text('Not rated yet'), findsWidgets); // OpenRouter is not rated
      // "My own API keys" lists every provider as before
      await tester.tap(find.byKey(const Key('llm-plan-keys')));
      await settle(tester);
      expect(find.byKey(const Key('llm-row-openai')), findsOneWidget);
      expect(find.byKey(const Key('llm-add')), findsNothing);
    });
  });

  group('4. the best-model question: once per batch, the real reason', () {
    final reset = DateTime.now().add(const Duration(hours: 20));
    Map<String, dynamic> asks(String id, String file) => jobJson(id, 'paused', file: file)
      ..['resume_reason'] = 'llm_choice'
      ..['resume_at'] = reset.millisecondsSinceEpoch ~/ 1000
      ..['llm_choice'] = {
        'step': 'dub script', 'best': 'gemini-3.8-flash', 'best_grade': 'best', 'reason': 'daily_limit',
        'reason_text': "Google Gemini's free daily limit is used up",
        'next': {'provider': 'groq', 'label': 'groq/openai/gpt-oss-120b', 'grade': 'good'},
        'others': <Object>[], 'reset_at': reset.millisecondsSinceEpoch ~/ 1000, 'policy': 'ask',
      };
    List<Map<String, dynamic>> five() => [for (var i = 1; i <= 5; i++) asks('j_$i', '/v/Show S01E0$i.mkv')];

    Future<ProviderContainer> pumpBanners(WidgetTester tester, FakeEngineApi api,
        {FakeNotifications? notes, bool front = true}) async {
      final scope = await fakeScope(api: api, notifications: notes, background: FakeBackgroundHost());
      await tester.binding.setSurfaceSize(const Size(1000, 680));
      late ProviderContainer c;
      await tester.pumpWidget(ProviderScope(
        overrides: scope,
        child: MacosApp(
          navigatorKey: rootNavigatorKey,
          debugShowCheckedModeBanner: false,
          home: MacosWindow(child: Consumer(builder: (context, ref, _) {
            c = ProviderScope.containerOf(context);
            // window behind: nothing on screen reads the list before the controller knows
            return front ? const NeedsChoiceBanners(location: '/library') : const SizedBox();
          })),
        ),
      ));
      c.read(backgroundControllerProvider).inFront = () => front;
      await c.read(queueProvider.notifier).refresh();
      await settle(tester);
      return c;
    }

    testWidgets('one banner for five videos; Continue all answers each with the next model', (tester) async {
      final api = FakeEngineApi(five());
      await pumpBanners(tester, api);
      expect(find.byKey(const Key('choice-batch')), findsOneWidget);
      expect(find.byKey(const Key('choice-banner-j_1')), findsNothing); // not one per video
      expect(text(tester, 'choice-batch-text'),
          "5 videos are waiting: Google Gemini's free daily limit is used up, resets "
          // now + 20 h is still today before 04:00 (CI runs at any hour)
          '${reset.day == DateTime.now().day ? '' : 'tomorrow '}'
          '${reset.hour.toString().padLeft(2, '0')}:${reset.minute.toString().padLeft(2, '0')}');
      expect(find.textContaining('busy'), findsNothing);
      expect(find.text('Continue all with GPT-OSS 120B on Groq'), findsOneWidget);
      await tester.tap(find.byKey(const Key('choice-all-continue')));
      await settle(tester);
      expect([for (var i = 1; i <= 5; i++) 'llm-choice j_$i continue'].every(api.calls.contains), isTrue);
    });

    testWidgets('Wait answers all; Choose per video shows each one', (tester) async {
      final api = FakeEngineApi(five());
      await pumpBanners(tester, api);
      await tester.tap(find.byKey(const Key('choice-per-video')));
      await settle(tester);
      expect(find.byKey(const Key('choice-banner-j_3')), findsOneWidget);
      await tester.tap(find.byKey(const Key('choice-all-wait')));
      await settle(tester);
      expect(api.calls.where((c) => c.endsWith(' wait')), hasLength(5));
    });

    testWidgets('the dialog: the real reason as its title and "Apply to all waiting videos"', (tester) async {
      final api = FakeEngineApi(five());
      await pumpBanners(tester, api);
      await tester.tap(find.byKey(const Key('choice-per-video')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('choice-open-j_2')));
      await settle(tester);
      expect(text(tester, 'choice-title'), "Google Gemini's free daily limit is used up");
      expect(find.text('Apply to all waiting videos (5)'), findsOneWidget);
      await tester.tap(find.byKey(const Key('choice-apply-all')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('choice-continue')));
      await settle(tester);
      expect(api.calls.where((c) => c.startsWith('llm-choice ') && c.endsWith(' continue')), hasLength(5));
    });

    testWidgets('window behind: ONE notification for the batch', (tester) async {
      final notes = FakeNotifications(state: 'granted');
      await pumpBanners(tester, FakeEngineApi(five()), notes: notes, front: false);
      expect(notes.shown, hasLength(1));
      expect(notes.shown.single.$2, startsWith("5 videos are waiting: Google Gemini's free daily limit is used up"));
      expect(notes.bounces, 1);
    });
  });

  group('5. queue status: where each job is', () {
    testWidgets('local steps on this Mac, the session job sets up, queued ones say when they start and finish',
        (tester) async {
      final api = FakeEngineApi([
        jobJson('j_prep', 'preparing', running: true, file: '/v/A 01.mkv'),
        jobJson('j_hold', 'waiting_gpu', running: true, file: '/v/A 02.mkv')
          ..['waiting'] = true
          ..['queue'] = {'provider': 'colab', 'place': 0, 'label': 'Setting up the GPU', 'setup_s': 300},
        jobJson('j_next', 'waiting_gpu', running: true, file: '/v/A 03.mkv')
          ..['waiting'] = true
          ..['queue'] = {'provider': 'colab', 'place': 1, 'label': 'Next on Colab', 'wait_s': 660, 'ready_s': 960},
        jobJson('j_asm', 'assembling', running: true, file: '/v/A 04.mkv'),
        jobJson('j_dub', 'dubbing', running: true, file: '/v/A 05.mkv'),
      ]);
      await pumpQueue(tester, api: api);
      expect(text(tester, 'where-j_prep'), 'Preparing on this Mac');
      expect(text(tester, 'where-j_hold'), 'On Colab: setting up the GPU (about 5 min)');
      expect(text(tester, 'where-j_next'), 'Starts in ~11 min · ready in ~16 min');
      expect(text(tester, 'where-j_asm'), 'Finishing on this Mac');
      expect(text(tester, 'where-j_dub'), 'Running on your Colab'); // only the job on the GPU says so
      expect(find.text('Running on your Colab'), findsOneWidget);
    });
  });

  group('6. every wait warning clears when the job continues', () {
    const file = '/v/Grand Blue S01E01.mkv';
    // (name, the waiting job, warning code + words, the job once it continues, the resumed reason or null)
    final cases = <(String, Map<String, dynamic> Function(), String, String, Map<String, dynamic> Function(), String?)>[
      ('internet', () => jobJson('j', 'paused', file: file)..['resume_reason'] = 'internet', 'wait_internet',
          'Waiting for internet…', () => jobJson('j', 'preparing', running: true, file: file), 'internet'),
      ('internet during a GPU run (same state)', () => jobJson('j', 'dubbing', running: true, file: file)
          ..['notice'] = {'message': 'Waiting for internet… (the GPU keeps working)'}, 'wait_internet',
          'Waiting for internet… (the GPU keeps working)', () => jobJson('j', 'dubbing', running: true, file: file),
          'internet'),
      ('internet during a GPU run, no resumed event', () => jobJson('j', 'dubbing', running: true, file: file)
          ..['notice'] = {'message': 'Waiting for internet… (the GPU keeps working)'}, 'wait_internet',
          'Waiting for internet… (the GPU keeps working)', () => jobJson('j', 'dubbing', running: true, file: file),
          null),
      ('disk', () => jobJson('j', 'paused', file: file)..['resume_reason'] = 'disk', 'wait_disk',
          'Only 1.2 GB is free.', () => jobJson('j', 'preparing', running: true, file: file), 'disk'),
      ('battery', () => jobJson('j', 'paused', file: file)..['resume_reason'] = 'battery', 'wait_battery',
          'Battery at 9 %, not charging.', () => jobJson('j', 'assembling', running: true, file: file), 'battery'),
      ('best model', () => jobJson('j', 'paused', file: file)
          ..['resume_reason'] = 'llm_best'
          ..['resume_at'] = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000, 'llm_best',
          "Waiting for the best language model: Google Gemini's free daily limit is used up.",
          () => jobJson('j', 'preparing', running: true, file: file), 'llm_best'),
      ('GPU wait (quota)', () => jobJson('j', 'paused', file: file)
          ..['resume_reason'] = 'gpu'
          ..['resume_at'] = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000, 'quota_wait',
          'Waiting for the Colab quota to reset.', () => jobJson('j', 'waiting_gpu', running: true, file: file), 'gpu'),
      ('sleep / restart', () => jobJson('j', 'paused', file: file)..['resume_reason'] = 'restart', 'interrupted',
          'The engine stopped while this job was dubbing.', () => jobJson('j', 'dubbing', running: true, file: file),
          'restart'),
    ];
    for (final (name, waiting, code, words, after, reason) in cases) {
      testWidgets(name, (tester) async {
        final api = FakeEngineApi([waiting()]);
        final events = FakeEvents();
        await pumpAt(tester, const QueueView(), await fakeScope(api: api, events: events));
        final c = ProviderScope.containerOf(tester.element(find.byType(QueueView)));
        await settle(tester);
        events.emit({'type': 'warning', 'job': 'j', 'code': code, 'message': words});
        await settle(tester);
        expect(c.read(queueProvider).jobs.single.warning, words);
        // the job continues
        final a = after();
        final sameState = a['state'] == waiting()['state'];
        api.jobs['j'] = a;
        if (!sameState) events.emit({'type': 'state', 'job': 'j', 'state': a['state'], 'from': waiting()['state']});
        if (reason != null) events.emit({'type': 'resumed', 'job': 'j', 'reason': reason, 'message': 'continues now'});
        if (sameState && reason == null) await c.read(queueProvider.notifier).refresh(); // only the 5 s re-read
        await settle(tester);
        final v = c.read(queueProvider).jobs.single;
        expect(v.warning, isNull);
        expect(find.textContaining(words), findsNothing);
        expect(find.textContaining('Waiting for internet'), findsNothing);
        expect(BackgroundController.line(v), isNot(contains('Waiting for internet')));
      });
    }
  });

  group('7. Ask Kodama', () {
    Future<void> askIt(WidgetTester tester, String q) async {
      await tab(tester, 'ask');
      await tester.enterText(find.byKey(const Key('ask-field')), q);
      await tester.tap(find.byKey(const Key('ask-go')));
      await settle(tester);
    }

    testWidgets('when every model fails, the real reasons are shown (never "busy")', (tester) async {
      final api = demoApi()
        ..askError = const ApiError('llm_unavailable',
            "Kodama couldn't ask a language model: Google Gemini's free daily limit is used up; Groq isn't answering "
            'right now.',
            'Try again in a little while, or add another provider in Settings → AI services.');
      await pump(tester, api);
      await askIt(tester, 'make Ippo louder');
      final err = tester.widget<ErrorLine>(find.byKey(const Key('ask-error')));
      expect(err.text, contains("Google Gemini's free daily limit is used up; Groq isn't answering right now."));
      expect(err.text, isNot(contains('busy')));
    });

    testWidgets('"line 3 is Kamogawa, not Takamura" shows as a speaker change to add to Fixes', (tester) async {
      final api = demoApi()
        ..askJson = [
          {
            'reply': 'Line 3 will be spoken by Kamogawa.',
            'proposal': [
              {'id': 0, 'type': 'lines', 'lines': [3], 'change': {'character': 'Kamogawa'},
                'label': '1 line (0:13-0:15) spoken by Kamogawa'},
            ],
            'provider': null,
            'calls': 0,
          },
        ];
      await pump(tester, api);
      await askIt(tester, 'line 3 is Kamogawa, not Takamura');
      expect(api.asked.single['text'], 'line 3 is Kamogawa, not Takamura');
      expect(find.text('1 line (0:13-0:15) spoken by Kamogawa'), findsOneWidget);
      expect(find.byKey(const Key('ask-item-0')), findsOneWidget);
    });
  });

  group('8. Wrong voice: new character, rename, outline chips', () {
    testWidgets('"Sounds most like" chips are outline with the %', (tester) async {
      await pumpReview(tester, demoApi());
      await fixLine(tester, 1, 'wrong_voice');
      final chip = tester.widget<AppButton>(find.byKey(const Key('voice-Aoki')));
      expect(chip.secondary, isTrue);
      expect(find.text('Aoki · 74 %'), findsOneWidget);
    });

    testWidgets('New character…: type a name, the line moves to them (a fix to re-dub)', (tester) async {
      final api = demoApi();
      await pumpReview(tester, api);
      await fixLine(tester, 2, 'wrong_voice');
      await tapKey(tester, 'char-new');
      expect(find.textContaining('a voice from their own lines'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('char-name')), "Opponent's coach");
      await tapKey(tester, 'char-name-ok');
      expect(text(tester, 'char-2'), "Opponent's coach");
      expect(find.byKey(const Key('pending-2')), findsOneWidget);
    });

    testWidgets('Rename character: series-wide, the voice stays, nothing to re-dub', (tester) async {
      final api = demoApi();
      await pumpReview(tester, api);
      final from = api.lineJson.firstWhere((l) => l['id'] == 1)['character'] as String;
      await fixLine(tester, 1, 'wrong_voice');
      await tapKey(tester, 'char-rename');
      await tester.enterText(find.byKey(const Key('char-name')), "Opponent's coach");
      await tapKey(tester, 'char-name-ok');
      expect(api.voicePatches.single, {
        'rename': {'from': from, 'to': "Opponent's coach", 'create': true},
      });
      expect(text(tester, 'char-1'), "Opponent's coach");
      expect(find.byKey(const Key('pending-1')), findsNothing); // a name, not a re-dub
    });
  });

  group('10. About Kodama', () {
    testWidgets('a back button returns to Settings', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 680));
      final router = GoRouter(initialLocation: '/settings/about', routes: [
        GoRoute(path: '/settings', builder: (_, _) => const Text('settings-page', key: Key('settings-page'))),
        GoRoute(path: '/settings/about', builder: (_, _) => const MacosWindow(child: AboutView())),
      ]);
      await tester.pumpWidget(ProviderScope(
        overrides: await fakeScope(api: FakeEngineApi([])),
        child: MacosApp.router(routerConfig: router, debugShowCheckedModeBanner: false),
      ));
      await settle(tester);
      expect(find.text('Settings'), findsOneWidget);
      await tester.tap(find.byKey(const Key('about-back')));
      await settle(tester);
      expect(find.byKey(const Key('settings-page')), findsOneWidget);
    });
  });

  group('11. Settings → Advanced: the tools status', () {
    test('what each tool is, installed or not, the engine version', () {
      final tmp = Directory.systemTemp.createTempSync('kodama_tools');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final bundle = Directory('${tmp.path}/bundle/engine')..createSync(recursive: true);
      File('${bundle.path}/BUILD').writeAsStringSync('abc123');
      final rt = RuntimePaths(bundle: '${tmp.path}/bundle', support: '${tmp.path}/support');
      expect(rt.toolsStatus().map((e) => e.$2).toSet(), {'not installed', 'not installed (only needed for that GPU)'});
      for (final f in [rt.python, rt.engineExe, '${rt.bin}/ffmpeg', '${rt.bin}/ffprobe', '${rt.bin}/colab', '${rt.bin}/kaggle']) {
        File(f).createSync(recursive: true);
      }
      rt.versionFile.writeAsStringSync('{"app": "1.0.0", "build": "abc123"}');
      final st = Map.fromEntries(rt.toolsStatus().map((e) => MapEntry(e.$1, e.$2)));
      expect(st['Kodama engine'], 'version 1.0.0 (build abc123)');
      expect(st['Python 3.12'], 'installed');
      expect(st['ffmpeg and ffprobe'], 'installed');
      expect(st['Colab and Kaggle tools'], 'installed');
    });

    testWidgets('a development copy says so (never "not installed" while dubbing works); Show in Finder for the log',
        (tester) async {
      final desktop = FakeDesktop();
      await pumpAt(tester, const SettingsView(initialTab: 3), await fakeScope(api: FakeEngineApi([]), desktop: desktop));
      await settle(tester);
      expect(find.textContaining('not installed'), findsNothing);
      expect(find.textContaining('Development copy: the engine runs from'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('engine-log-finder')));
      await tester.tap(find.byKey(const Key('engine-log-finder')));
      await settle(tester);
      expect(desktop.calls.last, allOf(startsWith('finder '), endsWith('engine.log')));
    });
  });

  group('12. Remove with fixes waiting asks first', () {
    testWidgets('"3 fixes waiting will be lost." · Cancel keeps it, Remove removes it; no question without fixes',
        (tester) async {
      final api = FakeEngineApi([
        jobJson('j_f', 'done', output: '/o/A [EN dub].mkv', file: '/v/A 01.mkv'),
        jobJson('j_n', 'done', output: '/o/B [EN dub].mkv', file: '/v/B 01.mkv'),
      ])
        ..reviewSaved['j_f'] = {
          'fixes': {'1': {'skip': true}, '2': {'skip': true}, '3': {'skip': true}},
        };
      await pumpQueue(tester, api: api);
      await tester.tap(find.byKey(const Key('remove-j_f')));
      await settle(tester);
      expect(text(tester, 'remove-warning-j_f'), '3 fixes waiting will be lost. The video file stays.');
      await tester.tap(find.byKey(const Key('cancel-remove-j_f')));
      await settle(tester);
      expect(api.jobs.containsKey('j_f'), isTrue);
      await tester.tap(find.byKey(const Key('remove-j_f')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('confirm-remove-j_f')));
      await settle(tester);
      expect(api.jobs.containsKey('j_f'), isFalse);
      // no fixes waiting: removed at once
      await tester.tap(find.byKey(const Key('remove-j_n')));
      await settle(tester);
      expect(find.byKey(const Key('remove-warning-j_n')), findsNothing);
      expect(api.jobs.containsKey('j_n'), isFalse);
    });
  });
}

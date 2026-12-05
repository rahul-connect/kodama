import 'package:aidub_studio/core/ui/app_button.dart';
import 'package:aidub_studio/app/window.dart';
import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/core/ui/tick_box.dart';
import 'package:aidub_studio/features/settings/presentation/settings_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'review_helpers.dart';
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle, text;
import 'review_screen_test.dart' show pumpReview;

/// M6b: works with any video (the add-video card) and the GPU fixes from the M6 test (waiting state on every
/// provider, short provider notices with Details, Move to Colab).
void main() {
  Future<FakeEngineApi> add(WidgetTester tester, Map<String, Map<String, dynamic>> sources) async {
    final api = FakeEngineApi([])..sources.addAll(sources);
    await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: sources.keys.toList()));
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    return api;
  }

  AppButton dubButton(WidgetTester tester) => tester.widget<AppButton>(find.byKey(const Key('dub')));

  group('the add-video card says what each video is dubbed from', () {
    testWidgets('English subtitles, translated subtitles, made from the speech', (tester) async {
      final api = await add(tester, {
        '/v/a.mkv': sourceJson(),
        '/v/b.mkv': sourceJson(mode: 'translate', summary: 'Japanese audio · Japanese subtitles — they will be '
            'translated to English', canSubtitle: true),
        '/v/c.mkv': sourceJson(mode: 'transcribe', summary: 'Japanese audio · no subtitles — English will be made '
            'from the speech', note: 'There are no text subtitles: … the quality may be lower than with subtitles.',
            canSubtitle: true),
      });
      expect(api.calls, containsAll(['source /v/a.mkv', 'source /v/b.mkv', 'source /v/c.mkv']));
      expect(text(tester, 'any-language'), 'Any language → English for now');
      expect(text(tester, 'source-0'), 'Japanese audio · English subtitles');
      expect(text(tester, 'source-1'), startsWith('Japanese audio · Japanese subtitles — they will be translated'));
      expect(text(tester, 'source-2'), 'Japanese audio · no subtitles — English will be made from the speech');
      expect(text(tester, 'source-note-2'), endsWith('the quality may be lower than with subtitles.'));
      expect(find.byKey(const Key('source-note-0')), findsNothing);
      expect(find.text('Dub 3 videos'), findsOneWidget);
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['files'], ['/v/a.mkv', '/v/b.mkv', '/v/c.mkv']);
      expect(api.lastCreate!['options'], isNot(contains('mode')));
    });

    testWidgets('English already: explained, not dubbed; "Only English subtitles" makes subtitles instead',
        (tester) async {
      final api = await add(tester, {
        '/v/en.mkv': sourceJson(mode: 'english', summary: 'English audio · no English subtitles', canDub: false,
            canSubtitle: true, reason: 'This video is already spoken in English, so there is nothing to dub. You can '
            'still add English subtitles made from the speech.'),
        '/v/ja.mkv': sourceJson(),
      });
      expect(text(tester, 'source-block-0'), startsWith('This video is already spoken in English'));
      expect(text(tester, 'source-block-0'), endsWith('Tick "Only English subtitles" for that.'));
      expect(find.text('Dub'), findsOneWidget); // only the Japanese one
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['files'], ['/v/ja.mkv']);
      expect(text(tester, 'source-block-0'), startsWith('This video is already spoken in English')); // stays staged

      await tester.tap(find.byKey(const Key('subs-only')));
      await settle(tester);
      expect(find.byKey(const Key('gpu-choice')), findsNothing); // no GPU for subtitles
      expect(find.byKey(const Key('source-block-0')), findsNothing);
      expect(find.text('Make subtitles'), findsOneWidget);
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['files'], ['/v/en.mkv']);
      expect(api.lastCreate!['options'], containsPair('mode', 'subtitles'));
    });

    testWidgets('only English videos with English subtitles: nothing to do, the button is off', (tester) async {
      await add(tester, {
        '/v/en.mkv': sourceJson(mode: 'english', summary: 'English audio · English subtitles', canDub: false,
            reason: 'This video is already spoken in English, so there is nothing to dub.'),
      });
      expect(dubButton(tester).onPressed, isNull);
      expect(text(tester, 'source-block-0'), 'This video is already spoken in English, so there is nothing to dub.');
      await tester.tap(find.byKey(const Key('subs-only')));
      await settle(tester);
      expect(dubButton(tester).onPressed, isNull);
      expect(text(tester, 'source-block-0'), 'Skipped: it already has English subtitles.');
    });

    testWidgets('a video with English subtitles is skipped in subtitles-only mode', (tester) async {
      final api = await add(tester, {
        '/v/ja.mkv': sourceJson(),
        '/v/nosubs.mkv': sourceJson(mode: 'transcribe', summary: 'Korean audio · no subtitles — English will be made '
            'from the speech', canSubtitle: true),
      });
      await tester.tap(find.byKey(const Key('subs-only')));
      await settle(tester);
      expect(text(tester, 'source-block-0'), 'Skipped: it already has English subtitles.');
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['files'], ['/v/nosubs.mkv']);
    });

    testWidgets('at 1000×680 with every line shown nothing overflows', (tester) async {
      await tester.binding.setSurfaceSize(Size(AppWindow.minSize.width - 200, AppWindow.minSize.height - 52));
      await add(tester, {
        '/v/A_very_long_file_name_of_an_episode_that_goes_on_and_on_Episode_01.mkv': sourceJson(mode: 'transcribe',
            summary: 'Japanese audio · image subtitles only (they cannot be read) — English will be made from the '
            'speech · the English audio track is kept', note: 'There are no text subtitles: the English is made from '
            'the speech (transcribed on this Mac, then translated), so the quality may be lower than with subtitles.',
            canSubtitle: true),
        '/v/en.mkv': sourceJson(mode: 'english', summary: 'English audio · no English subtitles', canDub: false,
            canSubtitle: true, reason: 'This video is already spoken in English, so there is nothing to dub.'),
      });
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const Key('subs-only')));
      await settle(tester);
      expect(tester.takeException(), isNull);
    });
  });

  group('a job: where its English came from; subtitles only', () {
    testWidgets('transcribed: the lower-quality note; subtitles only: no GPU wording', (tester) async {
      await pumpQueue(tester, api: FakeEngineApi([
        {...jobJson('j_t', 'dubbing', running: true), 'source': {'mode': 'transcribed', 'language': 'ja', 'note': '…'}},
        {...jobJson('j_x', 'done', output: '/o/x [EN subs].mkv', options: {'full': true, 'mode': 'subtitles'},
            gpu: 'manual'), 'source': {'mode': 'translated', 'language': 'ja', 'note': null}},
      ]));
      expect(text(tester, 'source-j_t'), 'English made from the speech: the quality may be lower than with subtitles');
      expect(text(tester, 'where-j_x'), 'English subtitles added (no dub)');
      expect(text(tester, 'source-j_x'), 'English translated from the video\'s own subtitles');
    });
  });

  group('GPU fixes', () {
    testWidgets('waiting on Kaggle (state dubbing): badge Waiting, no percent, no bar', (tester) async {
      await pumpQueue(tester, api: FakeEngineApi([
        {...jobJson('j_k', 'dubbing', running: true, gpu: 'kaggle', eta: {'percent': 53, 'eta_s': 900, 'stage': 'dubbing'},
            progress: {'chunk': 0, 'chunks': 3}), 'waiting': true},
      ]));
      final d = text(tester, 'details-j_k');
      expect(d, contains('Waiting for the GPU'));
      expect(d, isNot(contains('%')));
      expect(d, isNot(contains('part 1 of 3')));
      expect(find.byKey(const Key('bar-j_k')), findsNothing);
      expect(find.text('Waiting'), findsOneWidget);
      expect(find.text('Dubbing'), findsNothing);
    });

    test('the re-dub banner and every provider read the same waiting flag', () {
      for (final gpu in ['colab', 'kaggle', 'manual', 'local_nvidia']) {
        final j = Job.fromJson({...jobJson('j', 'dubbing', gpu: gpu, eta: {'percent': 53}), 'waiting': true});
        expect((j.isWaiting, j.progressPercent, j.statusLabel), (true, null, 'Waiting for the GPU'));
      }
      final busy = Job.fromJson(jobJson('j', 'dubbing', eta: {'percent': 53}));
      expect((busy.isWaiting, busy.progressPercent), (false, 53));
    });

    testWidgets('a provider notice: one short line, the details behind a click', (tester) async {
      await pumpQueue(tester, api: FakeEngineApi([
        {...jobJson('j_n', 'waiting_gpu', running: true, gpu: 'kaggle'),
          'notice': {'message': 'Colab had no GPU free, so it runs on Kaggle.',
                     'details': 'Colab: Colab refused a new GPU (precondition failed: too many active sessions). Try later.'}},
      ]));
      expect(text(tester, 'notice-j_n'), 'Colab had no GPU free, so it runs on Kaggle.');
      expect(find.byKey(const Key('notice-text-j_n')), findsNothing);
      await tester.tap(find.byKey(const Key('notice-details-j_n')));
      await settle(tester);
      expect(text(tester, 'notice-text-j_n'), startsWith('Colab: Colab refused a new GPU'));
    });

    testWidgets('long in the Kaggle queue and Colab free: Move to Colab', (tester) async {
      final api = FakeEngineApi([
        {...jobJson('j_q', 'waiting_gpu', running: true, gpu: 'kaggle'), 'waiting': true, 'move_to': 'colab'},
      ]);
      await pumpQueue(tester, api: api);
      await tester.tap(find.byKey(const Key('move-j_q')));
      await settle(tester);
      expect(api.calls, contains('move j_q colab'));
      expect(api.jobs['j_q']!['gpu_provider'], 'colab');
    });
  });

  group('queue clarity (M6c)', () {
    testWidgets('each waiting job shows its place; the list runs in the engine\'s order', (tester) async {
      await pumpQueue(tester, api: FakeEngineApi([
        {...jobJson('j_c', 'waiting_gpu', running: true, created: '2026-12-03T10:00:00Z'), 'waiting': true,
          'queue': {'provider': 'colab', 'place': 2, 'label': '2nd in queue', 'wait_s': 1500}, 'run_order': 2},
        {...jobJson('j_a', 'dubbing', running: true, created: '2026-12-03T08:00:00Z'), 'run_order': 0},
        {...jobJson('j_b', 'waiting_gpu', running: true, created: '2026-12-03T11:00:00Z'), 'waiting': true,
          'queue': {'provider': 'colab', 'place': 1, 'label': 'Next on Colab', 'wait_s': null}, 'run_order': 1},
        jobJson('j_done', 'done', output: '/o/x.mkv', created: '2026-12-03T12:00:00Z'),
      ]));
      expect(text(tester, 'details-j_b'), startsWith('Next on Colab'));
      expect(text(tester, 'details-j_c'), startsWith('2nd in queue, about 25 min'));
      expect(text(tester, 'details-j_c'), isNot(contains('%')));
      final y = [for (final id in ['j_a', 'j_b', 'j_c']) tester.getTopLeft(find.byKey(Key('job-$id'))).dy];
      expect(y[0] < y[1] && y[1] < y[2], isTrue, reason: 'run order, not newest first');
    });

    test('a queue place reads well', () {
      expect(const JobQueue(place: 3, label: '3rd in queue', waitS: 4500).text, '3rd in queue, about 1 h 15 min');
      expect(const JobQueue(place: 1, label: 'Next on Colab').text, 'Next on Colab');
    });

    testWidgets('"Use Kaggle in parallel" off: new jobs say so', (tester) async {
      final api = FakeEngineApi([])..sources['/v/a.mkv'] = sourceJson();
      await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/a.mkv']), prefs: {'kaggle_parallel': false});
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['options'], containsPair('kaggle_parallel', false));
    });
  });

  group('GPU setup speed settings (M6c)', () {
    Future<void> addAFix(WidgetTester tester) async {
      await openLine(tester, 2);
      await tester.tap(find.byKey(const Key('fix-2')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('fixmenu-2-edit')));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('edit-text')), 'Four times, Aoki.');
      await tester.tap(find.byKey(const Key('edit-save')));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 300));
      await settle(tester);
    }

    testWidgets('warm-up on the first fix: only when the setting is on, once per review', (tester) async {
      final api = demoApi()..gpu = const GpuSettings(warmupOnFix: true);
      await pumpReview(tester, api);
      expect(api.warmups, 0);
      await addAFix(tester);
      expect(api.warmups, 1);
      await openLine(tester, 3);
      await tester.tap(find.byKey(const Key('fix-3')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('fixmenu-3-edit')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('edit-keep')));
      await tester.tap(find.byKey(const Key('edit-save')));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 300));
      expect(api.warmups, 1);
    });

    testWidgets('warm-up off (the default): no GPU is started', (tester) async {
      final api = demoApi();
      await pumpReview(tester, api);
      await addAFix(tester);
      expect(api.warmups, 0);
    });

    testWidgets('Settings: both options off, the idle cost shown, Kaggle in parallel on', (tester) async {
      final api = FakeEngineApi([]);
      await tester.binding.setSurfaceSize(const Size(1100, 3200));
      await tester.pumpWidget(ProviderScope(
        retry: (_, _) => null,
        overrides: await fakeScope(api: api),
        child: const MacosApp(home: SettingsView(initialTab: 1), debugShowCheckedModeBanner: false),
      ));
      await settle(tester);
      expect(tester.widget<TickBox>(find.byKey(const Key('kaggle-parallel'))).value, isTrue);
      expect(tester.widget<TickBox>(find.byKey(const Key('keep-gpu'))).value, isFalse);
      expect(tester.widget<TickBox>(find.byKey(const Key('warmup-on-fix'))).value, isFalse);
      expect(text(tester, 'keep-gpu-cost'), endsWith('Costs about 0.3 Colab units for every 10 minutes it waits unused.'));
      await tester.tap(find.byKey(const Key('keep-gpu')));
      await settle(tester);
      expect(api.calls, contains('gpu settings 10 -'));
      expect(tester.widget<TickBox>(find.byKey(const Key('keep-gpu'))).value, isTrue);
    });
  });
}

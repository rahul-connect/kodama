// Screenshots of every screen with a fake engine, at the minimum window size and wide, on the real
// macOS renderer (real fonts, real macos_ui controls). Nothing starts an engine or touches a GPU.
//   cd app && flutter test integration_test/screens_test.dart -d macos
// PNGs go to $KODAMA_SHOTS (default: build/screens/). Look at them after a UI change; the test
// also fails on any overflow ("RenderFlex overflowed") at either size.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/engine/engine_supervisor.dart';
import 'package:kodama/core/engine/runtime.dart';
import 'package:kodama/core/ui/brand.dart';
import 'package:kodama/app/router.dart';
import 'package:kodama/app/window.dart';
import 'package:kodama/features/review/data/dub_player.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:macos_ui/macos_ui.dart';

import '../test/fakes.dart';
import '../test/queue_screen_test.dart' show conn, fakeScope;

final _shot = GlobalKey();

/// The window's content, for recorders that grab frames themselves (walkthrough_test.dart).
GlobalKey get shotKey => _shot;

bool _dark = false;

/// macos_ui clears the window background for the native vibrancy, so the PNG gets the window colour painted
/// behind it here.
/// Lazy lists at the minimum size: drag the content area until [key] is built, then show it.
Future<void> dragTo(WidgetTester tester, String key) async {
  final f = find.byKey(Key(key));
  for (var i = 0; i < 40 && f.evaluate().isEmpty; i++) {
    await tester.dragFrom(Offset(AppWindow.minSize.width * 0.65, AppWindow.minSize.height * 0.6), const Offset(0, -300));
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
}

/// A few frames, for screens with running progress (pumpAndSettle never settles there).
/// Choose [value] in the `MenuPick` with key [menu].
Future<void> pick(WidgetTester tester, String menu, Object value) async {
  await tester.ensureVisible(find.byKey(Key(menu)));
  await frames(tester);
  await tester.tap(find.descendant(of: find.byKey(Key(menu)), matching: find.byType(MacosPulldownButton)));
  await frames(tester);
  await tester.tap(find.byKey(ValueKey('menu-item-$value')).last);
  await frames(tester);
}

Future<void> frames(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> capture(WidgetTester tester, String name) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  final dir = Directory(Platform.environment['KODAMA_SHOTS'] ?? 'build/screens')..createSync(recursive: true);
  await tester.runAsync(() async {
    final b = _shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: 1);
    final rec = ui.PictureRecorder();
    Canvas(rec)
      ..drawRect(
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
        Paint()..color = _dark ? Brand.darkSidebar : const Color(0xFFF6F6F6), // dark: the native window background (sidebar token)
      )
      ..drawImage(img, Offset.zero, Paint());
    final out = await rec.endRecording().toImage(img.width, img.height);
    final png = await out.toByteData(format: ui.ImageByteFormat.png);
    File('${dir.path}/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
  });
}

Future<GoRouter> pumpApp(
  WidgetTester tester,
  Size size, {
  FakeEngineApi? api,
  bool setupDone = true,
  bool dark = false,
  EngineStatus status = const EngineStatus(EnginePhase.running, connection: conn),
  List<String>? picked,
  DubPlayer Function()? player,
  FakeEvents? events,
}) async {
  final scope = await fakeScope(
    status: status,
    events: events,
    api: api ?? demoApi(),
    desktop: FakeDesktop(picked: picked ?? [
      '/Users/me/Videos/Hajime_no_Ippo_New_Challenger_24.mkv',
      '/Users/me/Videos/Some_Korean_Drama_01.mkv',
      '/Users/me/Videos/An_English_Cartoon_01.mkv',
    ]),
    keys: FakeKeysStore()..values['gemini'] = 'k',
    prefs: {'setup_done': setupDone},
  );
  final container = ProviderContainer(
    overrides: [...scope, playerFactoryProvider.overrideWithValue(player ?? FakePlayer.new)],
    retry: (_, _) => null,
  );
  addTearDown(container.dispose);
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // dark mode as macOS sets it: the system appearance too (dynamic colours resolve against it)
  _dark = dark;
  tester.platformDispatcher.platformBrightnessTestValue = dark ? Brightness.dark : Brightness.light;
  addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: RepaintBoundary(
        key: _shot,
        child: ColoredBox(
          color: dark ? Brand.ink : const Color(0xFFFFFFFF), // the window behind the translucent parts
          child: MacosApp.router(
            debugShowCheckedModeBanner: false,
            theme: Brand.light(),
            darkTheme: Brand.dark(),
            themeMode: dark ? ThemeMode.dark : ThemeMode.light,
            builder: (context, child) => BrandBrightness(child: child ?? const SizedBox()), // as main.dart
            routerConfig: container.read(routerProvider),
          ),
        ),
      ),
    ),
  );
  return container.read(routerProvider);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const sizes = [
    ('min', AppWindow.minSize, false),
    ('wide', Size(1600, 1000), false),
    ('dark', AppWindow.minSize, true),
  ];
  for (final (label, size, dark) in sizes) {
    testWidgets('screens: $label', (tester) async {
      // a job waiting for the GPU (no percent) and a job whose speakers could not be identified
      final api = demoApi()
        ..jobs['j_wait'] = jobJson('j_wait', 'waiting_gpu', running: true, file: '/Users/me/Videos/Episode 05.mkv',
            eta: {'percent': 48, 'eta_s': 420, 'stage': 'waiting_gpu'})
        ..speakersJson = {
          'source': 'language model',
          'model': 'groq/openai/gpt-oss-120b',
          'warning': {
            'message': 'Speakers could not be identified for 10 of 40 lines (guessed by groq/openai/gpt-oss-120b).',
            'action': 'Set the right character on those lines (Fix → Wrong voice), or add a Gemini key / wait for its '
                'quota and prepare the clip again.',
          },
        }
        ..voicesJson = [
          {'character': 'Aoki', 'lines': 2, 'reference': null,
           'warning': 'no good voice reference: only 1.6 s of speech; its lines keep their own clip as the voice'},
        ];
      voicesApi(api); // M6: a series with a voice library
      // M6b: what each added video is dubbed from; a job on Kaggle waiting, with a short fallback notice
      api.sources
        ..['/Users/me/Videos/Some_Korean_Drama_01.mkv'] = sourceJson(mode: 'transcribe', canSubtitle: true,
            summary: 'Korean audio · image subtitles only (they cannot be read) — English will be made from the speech',
            note: 'There are no text subtitles: the English is made from the speech (transcribed on this Mac, then '
                'translated), so the quality may be lower than with subtitles.')
        ..['/Users/me/Videos/An_English_Cartoon_01.mkv'] = sourceJson(mode: 'english', canDub: false, canSubtitle: true,
            summary: 'English audio · no English subtitles', reason: 'This video is already spoken in English, so '
            'there is nothing to dub. You can still add English subtitles made from the speech.');
      api.jobs['j_kaggle'] = {
        ...jobJson('j_kaggle', 'dubbing', running: true, gpu: 'kaggle', file: '/Users/me/Videos/Episode 06.mkv',
            eta: {'percent': 53, 'eta_s': 900, 'stage': 'dubbing'}),
        'waiting': true,
        'move_to': 'colab',
        'notice': {'message': 'Colab had no GPU free, so it runs on Kaggle.', 'details': 'Colab: …'},
      };
      // v1 final: where each job is (the session job sets up, the next one starts / is ready) and one banner for the
      // videos waiting for the best model
      api.jobs['j_hold'] = {
        ...jobJson('j_hold', 'waiting_gpu', running: true, file: '/Users/me/Videos/Episode 07.mkv'),
        'waiting': true,
        'queue': {'provider': 'colab', 'place': 0, 'label': 'Setting up the GPU', 'setup_s': 300},
      };
      api.jobs['j_next'] = {
        ...jobJson('j_next', 'waiting_gpu', running: true, file: '/Users/me/Videos/Episode 08.mkv'),
        'waiting': true,
        'queue': {'provider': 'colab', 'place': 1, 'label': 'Next on Colab', 'wait_s': 660, 'ready_s': 960},
      };
      final reset = DateTime.now().add(const Duration(hours: 20)).millisecondsSinceEpoch ~/ 1000;
      for (final id in ['j_c1', 'j_c2']) {
        api.jobs[id] = {
          ...jobJson(id, 'paused', file: '/Users/me/Videos/Show ${id.substring(3)}.mkv'),
          'resume_reason': 'llm_choice',
          'resume_at': reset,
          'llm_choice': {
            'step': 'dub script', 'best': 'gemini-3.8-flash', 'best_grade': 'best', 'reason': 'daily_limit',
            'reason_text': "Google Gemini's free daily limit is used up",
            'next': {'provider': 'groq', 'label': 'groq/openai/gpt-oss-120b', 'grade': 'good'},
            'others': <Object>[], 'reset_at': reset, 'policy': 'ask',
          },
        };
      }
      final router = await pumpApp(tester, size, dark: dark, api: api);
      await capture(tester, '${label}_library');
      await tester.tap(find.byKey(const Key('add-videos')));
      await tester.pump();
      await pick(tester, 'clip-0', 'clip');
      await tester.enterText(find.byKey(const Key('clip-start-0')), '1:45');
      await capture(tester, '${label}_library_clip');
      await pick(tester, 'mode-0', 'subs');
      await capture(tester, '${label}_library_subtitles');
      await pick(tester, 'mode-0', 'dub');
      await tester.tap(find.byKey(const Key('series-change-0')));
      await tester.pump();
      await capture(tester, '${label}_library_series');
      router.go('/settings');
      await capture(tester, '${label}_settings'); // General
      for (final tab in ['tab-ai', 'tab-storage', 'advanced']) {
        await tester.tap(find.byKey(Key(tab)));
        await capture(tester, '${label}_settings_${tab.replaceAll('tab-', '')}');
      }
      router.go('/settings/about'); // what Kodama is, why, your data, responsible use, links
      await capture(tester, '${label}_about');
      router.go('/settings/about/acknowledgements');
      await capture(tester, '${label}_acknowledgements');
      router.go('/setup');
      await capture(tester, '${label}_setup_1');
      await tester.tap(find.byKey(const Key('next')));
      await capture(tester, '${label}_setup_2');
      await tester.tap(find.byKey(const Key('next')));
      await capture(tester, '${label}_setup_3');
    });
  }

  // Watch & review alone (run with --plain-name "review screens"): the redesign at 1000×680 and wide
  for (final (label, size, dark) in [('min', AppWindow.minSize, false), ('wide', const Size(1600, 1000), false), ('dark', AppWindow.minSize, true)]) {
    testWidgets('review screens: $label', (tester) async {
      final reset = DateTime.now().add(const Duration(hours: 9));
      final api = demoApi()
        ..speakersJson = {
          'source': 'none',
          'model': 'failed: grouping by voice only',
          'warning': {
            'message': "Gemini's free limit for today is used up, so speakers couldn't be named.",
            'action': 'Kodama will name them automatically after it resets, or set them yourself with Fix → Wrong voice.',
            'details': 'Speaker names: failed; Gemini: gemini-3.8-flash over its quota (429 RESOURCE_EXHAUSTED)',
            'code': 'llm_quota',
            'retry_at': reset.millisecondsSinceEpoch / 1000,
          },
        };
      voicesApi(api);
      api.askJson = [
        {
          'reply': "I'll redo Ippo's lines with more fire and fix how Aoki is said.",
          'proposal': [
            {'id': 0, 'type': 'lines', 'lines': [2], 'change': {'new_take': true, 'stronger_emotion': true, 'emotion': 'fierce'},
             'label': 'Re-do 1 line of Ippo (0:08-0:12), sounding fierce'},
            {'id': 1, 'type': 'name', 'name': 'Aoki', 'say': 'Ah-oh-kee', 'lines': [4],
             'label': 'Say "Aoki" as "Ah-oh-kee" (whole series)'},
            {'id': 2, 'type': 'voice', 'character': 'Ippo', 'lines': [2],
             'label': 'Choose another voice for Ippo (whole series; 1 line here)'},
          ],
          'estimate': {'lines': 2, 'total_s': 540, 'setup_s': 350, 'summary': 'about 9 min on the GPU'},
          'note': '',
        },
      ];
      api.alternativesJson['Ippo'] = [
        {'id': 'alt1', 'clips': ['c_i3'], 'seconds': 5.2, 'episode': 'Hajime_no_Ippo_New_Challenger_24', 'text': 'Okay, here I go.'},
        {'id': 'alt2', 'clips': ['c_i4', 'c_i5'], 'seconds': 6.1, 'episode': 'Hajime_no_Ippo_Rising_02', 'text': "I won't lose!"},
      ];
      final router = await pumpApp(tester, size, api: api, dark: dark);
      await tester.pumpAndSettle();
      router.go('/review/j_done');
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review');
      // a line expanded with its Fix menu
      await tester.tap(find.byKey(const Key('jump-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fix-2')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_fix_menu');
      await tester.tap(find.byKey(const Key('fixmenu-2-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('edit-text')), 'Four times, Aoki.');
      await tester.tap(find.byKey(const Key('edit-save')));
      await tester.pumpAndSettle();
      // v1 final: Fix → Wrong voice (outline "Sounds most like" chips, New character…, Rename…)
      await tester.tap(find.byKey(const Key('jump-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fix-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fixmenu-1-wrong_voice')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('char-new')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_wrong_voice');
      await tester.ensureVisible(find.byKey(const Key('quick-cancel')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('quick-cancel')));
      await tester.pumpAndSettle();
      // the shortcuts popover
      await tester.tap(find.byKey(const Key('shortcuts')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_shortcuts');
      await tester.tap(find.byKey(const Key('shortcuts')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('tab-fixes')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_fixes');
      // M7e part 2: Ask Kodama with a proposal, then the voice choice
      await tester.tap(find.byKey(const Key('tab-ask')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('ask-field')), "Ippo sounds too calm, Aoki is said wrong, and I don't like Ippo's voice");
      await tester.tap(find.byKey(const Key('ask-go')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_ask');
      await tester.ensureVisible(find.byKey(const Key('ask-voice-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ask-voice-2')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_voice_choice');
      await tester.tap(find.byKey(const Key('voice-close')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('toggle-panel')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_no_panel');
    });
  }

  // Dub quality (run with --plain-name "dub quality screens"): the line row (Fixed marker, one problem line, the
  // suggested fix) and the Fixes tab items (what changes, play, edit, remove), at 1000×680 light and dark
  for (final (label, dark) in [('min', false), ('dark', true)]) {
    testWidgets('dub quality screens: $label', (tester) async {
      final api = demoApi();
      final router = await pumpApp(tester, AppWindow.minSize, api: api, dark: dark);
      await tester.pumpAndSettle();
      router.go('/review/j_done');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('jump-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fix-2')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_quality_row');
      await tester.tap(find.byKey(const Key('suggested-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('jump-4')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fix-4')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fixmenu-4-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('edit-text')), 'See you later, Haru.');
      await tester.tap(find.byKey(const Key('edit-save')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('tab-fixes')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_quality_fixes');
    });
  }

  // The dark theme (run with --plain-name "dark theme screens"): Library cards and badges, Watch & review with an open
  // line, Settings → General with Appearance, and a dialog. Look at the PNGs for unreadable text.
  for (final dark in [false, true]) {
    testWidgets('add-videos list (${dark ? 'dark' : 'light'})', (tester) async {
      final label = dark ? 'dark' : 'light';
      final both = sourceJson(summary: 'Dubbing: Japanese (track 2) → English · English subtitles · English (track 1) kept');
      both['audio'] = [
        {'index': 1, 'language': 'en', 'tag': 'eng', 'detected': 'en', 'title': null, 'default': true, 'number': 1},
        {'index': 2, 'language': 'ja', 'tag': 'jpn', 'detected': 'ja', 'title': null, 'default': false, 'number': 2},
      ];
      both['plan']['audio_track'] = 2;
      final unsure = sourceJson(summary: 'Dubbing: Japanese (track 1) → English · no English subtitles — English will '
          'be made from the speech', canSubtitle: true)..['plan']['sure'] = false;
      final api = FakeEngineApi([])
        ..estimateNote = 'Language models: about 30 requests are needed and 12 are left today; some scripts wait '
            'until 09:00.';
      api.sources
        ..['/Users/me/Videos/Tomb.Raider.King.S01E12.Tomb.Raider.King.1080p.KOR.MSubs-Pinecone.mkv'] = sourceJson()
        ..['/Users/me/Videos/Movie.2019.2160p.mkv'] = sourceJson()
        ..['/Users/me/Videos/Black.Clover.S01E05.1080p.Dual-Audio.mkv'] = both
        ..['/Users/me/Videos/Hajime_no_Ippo_Rising_02.mkv'] = unsure;
      api.videoSeconds['/Users/me/Videos/Hajime_no_Ippo_Rising_02.mkv'] = 1380;
      api.videoSeconds['/Users/me/Videos/Movie.2019.2160p.mkv'] = 14 * 3600; // a large batch
      api.missingFiles = {'/Users/me/Videos/Old_Episode_03.mkv'};
      api.draftsJson = [{'file': '/Users/me/Videos/Old_Episode_03.mkv', 'choices': {'ticked': true}}];
      await pumpApp(tester, AppWindow.minSize, dark: dark, api: api, picked: api.sources.keys.toList());
      await tester.tap(find.byKey(const Key('add-videos')));
      await frames(tester);
      await pick(tester, 'clip-1', 'clip');
      await tester.enterText(find.byKey(const Key('clip-start-1')), '1:45');
      await tester.enterText(find.byKey(const Key('clip-end-1')), '3:45');
      await pick(tester, 'mode-4', 'subs');
      await tester.pump(const Duration(milliseconds: 400));
      await frames(tester);
      await tester.dragFrom(Offset(AppWindow.minSize.width * 0.65, AppWindow.minSize.height * 0.4), const Offset(0, 2000));
      await frames(tester);
      await capture(tester, 'add_videos_$label');
      await tester.dragFrom(Offset(AppWindow.minSize.width * 0.65, AppWindow.minSize.height * 0.6), const Offset(0, -400));
      await frames(tester);
      await capture(tester, 'add_videos_${label}_total');
      await tester.tap(find.byKey(const Key('dub')));
      await frames(tester);
      await capture(tester, 'add_videos_${label}_large');
    });
  }

  testWidgets('dark theme screens', (tester) async {
    final reset = DateTime.now().add(const Duration(hours: 3));
    final api = demoApi()
      ..jobs['j_wait'] = jobJson('j_wait', 'waiting_gpu', running: true, file: '/Users/me/Videos/Episode 05.mkv',
          eta: {'percent': 48, 'eta_s': 420, 'stage': 'waiting_gpu'})
      ..jobs['j_failed'] = (jobJson('j_failed', 'failed', file: '/Users/me/Videos/Episode 07.mkv')
        ..['error'] = {'code': 'prepare_failed', 'message': 'Something went wrong in the engine.',
                       'action': 'Press Try again; it continues from the last finished step.'})
      ..jobs['j_disk'] = (jobJson('j_disk', 'paused', file: '/Users/me/Videos/Episode 08.mkv')
        ..['resume_reason'] = 'disk'
        ..['disk_need_gb'] = 3)
      ..jobs['j_choice'] = (jobJson('j_choice', 'paused', file: '/Users/me/Videos/Episode 09.mkv')
        ..['resume_reason'] = 'llm_choice'
        ..['resume_at'] = reset.millisecondsSinceEpoch ~/ 1000
        ..['llm_choice'] = {
          'step': 'dub script', 'best': 'gemini-3.8-flash', 'best_grade': 'best',
          'next': {'provider': 'groq', 'label': 'groq/openai/gpt-oss-120b', 'grade': 'good'},
          'others': <Object>[], 'reset_at': reset.millisecondsSinceEpoch ~/ 1000, 'policy': 'ask',
        });
    api.lineJson[3]
      ..['flags'] = ['voice_mismatch']
      ..['checks'] = ['voice_mismatch']
      ..['suggested_fix'] = {'kind': 'redub_voice', 'label': "Re-dub in Aoki's voice",
                             'fields': {'new_take': true, 'voice_bank': true}};
    api.reviewSaved['j_done'] = {'fixes': {'1': {'new_take': true, 'more_room': true}}};
    final router = await pumpApp(tester, AppWindow.minSize, api: api, dark: true);
    await frames(tester);
    await capture(tester, 'darktheme_library');
    await tester.drag(find.byType(Scrollable).last, const Offset(0, -500));
    await frames(tester);
    await capture(tester, 'darktheme_library_more');
    await tester.tap(find.byKey(const Key('choice-open-j_choice')));
    await frames(tester);
    await capture(tester, 'darktheme_dialog');
    await tester.tapAt(const Offset(5, 5));
    await frames(tester);
    router.go('/review/j_done');
    await frames(tester);
    await tester.tap(find.byKey(const Key('jump-3')));
    await frames(tester);
    await tester.tap(find.byKey(const Key('fix-3')));
    await frames(tester);
    await capture(tester, 'darktheme_review_open');
    router.go('/settings');
    await frames(tester);
    await capture(tester, 'darktheme_settings_general');
    await tester.tap(find.byKey(const Key('tab-ai')));
    await frames(tester);
    await capture(tester, 'darktheme_settings_ai');
  });

  // Watch & review follow-ups (run with --plain-name "review work screens"): one status icon per row (fix waiting,
  // fixed grey / orange, possible problem) and an open line with "Suggested fix:" + the reason, light and dark
  for (final (label, dark) in [('min', false), ('dark', true)]) {
    testWidgets('review work screens: $label', (tester) async {
      final api = demoApi()
        ..voicesNoteJson = {
          'message': '3 minor characters had too little speech to copy, so Kodama gave them matching voices.',
          'characters': ['Yagi', 'Referee', 'Announcer'],
        };
      api.lineJson[2]['suggested_fix'] = {
        'kind': 'keep_original',
        'label': 'Keep the original',
        'fields': {'skip': true},
        'reason': "Several people speak at once, which can't be copied well.",
      };
      api.lineJson[3]
        ..['flags'] = ['voice_mismatch']
        ..['checks'] = ['voice_mismatch']
        ..['suggested_fix'] = {
          'kind': 'redub_voice',
          'label': "Re-dub in Aoki's voice",
          'fields': {'new_take': true, 'voice_bank': true},
        };
      api.lineJson.add({
        'id': 5, 'start': 60.0, 'end': 61.0, 'sub_text': 'Here too?', 'dub_text': 'Here too?', 'character': 'Ippo',
        'skip': false, 'flags': <String>[], 'warnings': <String>[], 'heard': null, 'versions': 1,
      });
      api.reviewSaved['j_done'] = {
        'fixes': {'1': {'new_take': true, 'more_room': true}},
        'marks': [5],
      };
      final router = await pumpApp(tester, AppWindow.minSize, api: api, dark: dark);
      await tester.pumpAndSettle();
      router.go('/review/j_done');
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_icons');
      await tester.tap(find.byKey(const Key('jump-3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fix-3')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_review_open');
    });
  }

  testWidgets('screens: whole settings page at the minimum width', (tester) async {
    final router = await pumpApp(tester, Size(AppWindow.minSize.width, 2200));
    router.go('/settings');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('advanced')));
    await capture(tester, 'min_settings_all');
  });

  // M7b: the first run of a release build: the setup asks before installing, then shows the steps.
  for (final (label, dark) in [('min', false), ('dark', true)]) {
    testWidgets('screens: first run ($label)', (tester) async {
      final router = await pumpApp(tester, AppWindow.minSize,
          dark: dark, setupDone: false, status: const EngineStatus(EnginePhase.needsInstall));
      router.go('/setup');
      await capture(tester, '${label}_setup_install');
    });
    testWidgets('screens: installing ($label)', (tester) async {
      final router = await pumpApp(tester, AppWindow.minSize,
          dark: dark,
          setupDone: false,
          status: const EngineStatus(EnginePhase.installing,
              message: 'Installing Kodama\'s engine: Installing speech and audio tools (the longest step)…',
              progress: InstallProgress(3, 'Installing speech and audio tools (the longest step)',
                  detail: 'Prepared 61 packages in 2m 12s')));
      router.go('/setup');
      await capture(tester, '${label}_setup_installing');
    });
  }

  // M7d: works with the user's computer and choices.
  for (final (label, dark) in [('min', false), ('dark', true)]) {
    testWidgets('screens: language models, no GPU, repair ($label)', (tester) async {
      final api = demoApi()
        ..llmConfigured = {}
        ..local = const [LocalServer(id: 'ollama', name: 'Ollama', url: 'http://127.0.0.1:11434/v1', models: ['qwen3:8b'])]
        ..healthInfo = const HealthInfo(ok: false, problems: [
          HealthProblem(id: 'ffprobe', message: 'The video tool ffprobe is missing or does not start.',
              action: 'Press Repair: Kodama downloads its tools again.', repair: 'runtime'),
        ]);
      final router = await pumpApp(tester, Size(AppWindow.minSize.width, 2600), api: api, dark: dark);
      router.go('/settings');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('tab-ai')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_settings_llm');
      router.go('/library');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-videos')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_library_setup_needed');
    });
    testWidgets('screens: broken runtime ($label)', (tester) async {
      final router = await pumpApp(tester, AppWindow.minSize,
          dark: dark,
          status: const EngineStatus(EnginePhase.needsRepair,
              message: 'Some of Kodama\'s tools are missing or damaged.',
              action: 'Press Repair. It downloads them again into Kodama\'s own folder; your videos, jobs and keys stay.',
              detail: 'The video tool ffmpeg is missing.\nPython is missing.'));
      router.go('/library');
      await capture(tester, '${label}_library_repair');
    });
    testWidgets('screens: uninstall ($label)', (tester) async {
      final router = await pumpApp(tester, AppWindow.minSize, dark: dark);
      router.go('/settings');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('advanced')));
      await tester.pumpAndSettle();
      await dragTo(tester, 'uninstall');
      await tester.tap(find.byKey(const Key('uninstall')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_uninstall');
    });
  }

  // v1.0.4: the best-model question counts down to the next model.
  for (final (label, dark) in [('min', false), ('dark', true)]) {
    testWidgets('screens: best-model question with the countdown ($label)', (tester) async {
      final reset = DateTime.now().add(const Duration(hours: 3)).millisecondsSinceEpoch ~/ 1000;
      final soon = DateTime.now().add(const Duration(minutes: 4, seconds: 32)).millisecondsSinceEpoch ~/ 1000;
      final api = demoApi()
        ..jobs['j_choice'] = (jobJson('j_choice', 'paused', file: '/Users/me/Videos/Episode 09.mkv')
          ..['resume_reason'] = 'llm_choice'
          ..['resume_at'] = soon
          ..['llm_choice'] = {
            'step': 'dub script', 'best': 'gemini-3.8-flash', 'best_grade': 'best', 'reason': 'daily_limit',
            'reason_text': "Google Gemini's free daily limit is used up",
            'next': {'provider': 'groq', 'label': 'groq/openai/gpt-oss-120b', 'grade': 'good'},
            'others': <Object>[], 'reset_at': reset, 'continue_at': soon, 'policy': 'ask',
          });
      await pumpApp(tester, AppWindow.minSize, api: api, dark: dark);
      await frames(tester);
      await capture(tester, '${label}_choice_banner');
      await tester.ensureVisible(find.byKey(const Key('choose-model-j_choice')));
      await tester.tap(find.byKey(const Key('choose-model-j_choice')));
      await frames(tester);
      await capture(tester, '${label}_choice_countdown');
    });
  }

  // M7d part 2: This computer, wizard defaults, quota waits.
  for (final (label, dark) in [('min', false), ('dark', true)]) {
    testWidgets('screens: wizard plan on an NVIDIA PC + the download explainer ($label)', (tester) async {
      final api = demoApi()..sys = SystemInfo.fromJson(capableSystem('cuda'));
      final router = await pumpApp(tester, AppWindow.minSize, api: api, setupDone: false, dark: dark);
      router.go('/setup');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('next')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_setup_plan_pc');
      await tester.ensureVisible(find.byKey(const Key('local-download')));
      await tester.tap(find.byKey(const Key('local-download')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_local_explain');
    });
    testWidgets('screens: wizard on the 8 GB M1 ($label)', (tester) async {
      final router = await pumpApp(tester, AppWindow.minSize, setupDone: false, dark: dark);
      router.go('/setup');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('next')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_setup_plan_m1');
      await tester.tap(find.byKey(const Key('next')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_setup_keys_m1');
    });
    testWidgets('screens: jobs waiting for a quota reset ($label)', (tester) async {
      final ts = DateTime.now().add(const Duration(hours: 9)).millisecondsSinceEpoch / 1000;
      final api = FakeEngineApi([
        jobJson('j_wait', 'paused', file: '/Users/me/Videos/Hajime_no_Ippo_Rising_02.mkv')
          ..['resume_at'] = ts
          ..['resume_reason'] = 'llm',
        jobJson('j_part', 'partial', file: '/Users/me/Videos/Hajime_no_Ippo_S03E02.mkv', gpu: 'kaggle',
            output: '/Users/me/Movies/Kodama/S03E02 (partial).mkv')
          ..['resume_at'] = ts
          ..['resume_reason'] = 'gpu',
        jobJson('j_new', 'queued', file: '/Users/me/Videos/Hajime_no_Ippo_New_Challenger_24.mkv'),
      ]);
      api.preflights['j_new'] = const Preflight(
          summary: 'About 15 of 23 min can be dubbed today; the rest continues automatically after 01:00.',
          limitedBy: 'gpu');
      final router = await pumpApp(tester, AppWindow.minSize, api: api, dark: dark);
      router.go('/library');
      await capture(tester, '${label}_library_quota');
    });
    testWidgets('screens: a finished job whose file is missing ($label)', (tester) async {
      final api = FakeEngineApi([
        jobJson('j_gone', 'done',
            file: '/Users/me/Downloads/[Kitefox] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6].mkv',
            output: '/Users/me/Movies/Kodama/[Kitefox] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6] [EN dub].mkv',
            options: {'full': false, 'start': '3:01', 'duration': 83.0})
          ..['output_exists'] = false,
        jobJson('j_ok', 'done', file: '/Users/me/Videos/Hajime_no_Ippo_S03E02.mkv', output: '/Users/me/Movies/Kodama/x.mkv')
          ..['output_exists'] = true,
      ]);
      final router = await pumpApp(tester, AppWindow.minSize, api: api, dark: dark);
      router.go('/library');
      await capture(tester, '${label}_library_missing');
    });
    testWidgets('screens: M8b library card + add-video card ($label)', (tester) async {
      final api = FakeEngineApi([
        jobJson('j_del', 'done', file: '/Users/me/Videos/Hajime_no_Ippo_S03E02.mkv', output: '/Users/me/.Trash/x.mkv')
          ..['output_exists'] = false
          ..['output_state'] = 'deleted',
        jobJson('j_up', 'failed', file: '/Users/me/Downloads/Digimon Universe App Monsters 01-02.mkv', error: {
          'code': 'gpu_upload_failed',
          'message': 'The upload to Colab did not finish.',
          'action': 'Press Try again: the parts already uploaded are kept.',
          'details': 'upload of part 2: connection reset after 3 tries',
        }),
      ]);
      api.sources
        ..['/Users/me/Videos/Dual_Audio_Movie.mkv'] = {
          'file': '/Users/me/Videos/Dual_Audio_Movie.mkv', 'duration_s': 7200.0,
          'audio': [
            {'index': 1, 'number': 1, 'language': 'ja', 'default': true, 'sure': true},
            {'index': 2, 'number': 2, 'language': 'ko', 'default': false, 'sure': true},
            {'index': 3, 'number': 3, 'language': 'es', 'default': false, 'sure': true},
          ],
          'subtitles': <Map<String, dynamic>>[],
          'plan': {'mode': 'subtitles', 'audio_track': 1, 'language': 'ja', 'sure': true,
            'summary': 'Dubbing: Japanese (track 1) → English · English subtitles · Other audio kept: Korean, Spanish',
            'other_audio': ['Korean (track 2)', 'Spanish (track 3)'], 'can_dub': true, 'can_subtitle': false},
        }
        ..['/Users/me/Videos/Thai_Movie_eng_tag.mkv'] = (sourceJson(mode: 'english', canDub: false, canSubtitle: true,
            summary: 'Dubbing: English (track 1) · no English subtitles',
            reason: 'This video is already spoken in English, so there is nothing to dub.')
          ..['plan']['language'] = 'en'
          ..['plan']['can_force'] = true);
      final router = await pumpApp(tester, AppWindow.minSize, api: api, dark: dark,
          picked: api.sources.keys.toList());
      router.go('/library');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('error-details')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_m8b_library');
      await tester.tap(find.byKey(const Key('add-videos')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_m8b_cards');
    });
    testWidgets('screens: Settings with This computer ($label)', (tester) async {
      final api = demoApi()..sys = SystemInfo.fromJson(capableSystem('mps', state: 'ready'));
      final router = await pumpApp(tester, Size(AppWindow.minSize.width, 2600), api: api, dark: dark);
      router.go('/settings');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('tab-ai')));
      await tester.pumpAndSettle();
      await capture(tester, '${label}_settings_local');
    });
  }
}

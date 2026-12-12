import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/platform/hardware.dart';
import 'package:kodama/features/setup/presentation/runtime_install.dart';
import 'package:kodama/core/api/engine_api.dart';
import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/engine/engine_providers.dart';
import 'package:kodama/core/engine/engine_supervisor.dart';
import 'package:kodama/core/platform/desktop.dart';
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:kodama/features/settings/data/keys_store.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:kodama/core/permissions/permissions.dart';

import 'package:kodama/core/platform/bookmarks.dart';
import 'package:kodama/core/platform/notify.dart';

import 'package:kodama/core/engine/runtime.dart' show RuntimePaths;

import 'package:kodama/core/platform/background.dart';
import 'fakes.dart';
import 'review_helpers.dart' show pickMenu;

const conn = EngineConnection(port: 1234, token: 't');

/// The provider overrides every screen test needs: fake engine, events, Finder, Keychain, prefs.
Future<List<Override>> fakeScope({
  required FakeEngineApi api,
  FakeEvents? events,
  FakeDesktop? desktop,
  FakeKeysStore? keys,
  EngineStatus status = const EngineStatus(EnginePhase.running, connection: conn),
  Map<String, Object> prefs = const {},
  HardwareFacts hardware = fakeHardware,
  BuildIdentity identity = const BuildIdentity(adHoc: false, build: 'test'),
  FakeNotifications? notifications,
  RuntimePaths? runtime, // a release build (null: development)
  FakeBookmarks? bookmarks,
  FakeBackgroundHost? background,
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final sp = await SharedPreferences.getInstance();
  final running = status.isRunning;
  return [
    sharedPrefsProvider.overrideWithValue(sp),
    engineStatusProvider.overrideWith((ref) => Stream.value(status)),
    engineApiProvider.overrideWithValue(running ? api : null),
    engineEventsProvider.overrideWithValue(running ? (events ?? FakeEvents()) : null),
    desktopProvider.overrideWithValue(desktop ?? FakeDesktop()),
    keysStoreProvider.overrideWithValue(keys ?? FakeKeysStore()),
    hardwareProvider.overrideWith((ref) async => hardware),
    runtimePathsProvider.overrideWithValue(runtime),
    // M7d: how the app is signed (no codesign call in tests); a test may override it again
    buildIdentityProvider.overrideWith((ref) async => identity),
    // M7d: no system notifications in tests ("unsupported" unless a test gives its own)
    notificationsProvider.overrideWithValue(notifications ?? FakeNotifications()),
    bookmarksProvider.overrideWithValue(bookmarks ?? FakeBookmarks()),
    backgroundHostProvider.overrideWithValue(background ?? FakeBackgroundHost()), // M8c: no menu bar in tests
  ];
}

Future<void> pumpScreen(WidgetTester tester, Widget screen, List<Override> overrides) async {
  await tester.binding.setSurfaceSize(const Size(1100, 1500));
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: overrides,
    child: MacosApp(home: screen, debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
}

Future<void> pumpQueue(
  WidgetTester tester, {
  required FakeEngineApi api,
  FakeEvents? events,
  FakeDesktop? desktop,
  EngineStatus status = const EngineStatus(EnginePhase.running, connection: conn),
  Map<String, Object> prefs = const {},
}) async =>
    pumpScreen(tester, const QueueView(),
        await fakeScope(api: api, events: events, desktop: desktop, status: status, prefs: prefs));

/// Running jobs show an indeterminate spinner, so pumpAndSettle would never settle.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

String text(WidgetTester tester, String key) => tester.widget<Text>(find.byKey(Key(key))).data!;

void main() {
  testWidgets('first-time user: empty state with the three steps; output folder defaults to Movies', (tester) async {
    await pumpQueue(tester, api: FakeEngineApi([]));
    expect(find.byKey(const Key('empty-state')), findsOneWidget);
    expect(find.text('Dub your first video'), findsOneWidget);
    expect(find.byKey(const Key('section-active')), findsNothing);
    expect(text(tester, 'output-dir'), endsWith('/Movies/Kodama'));
  });

  testWidgets('sections, friendly titles, plain language, Finder actions, error + fix', (tester) async {
    final desktop = FakeDesktop();
    final api = FakeEngineApi([
      jobJson('j_done', 'done', output: '/out/Ep1 [EN dub].mkv', file: '/v/Hajime_no_Ippo_sample.mkv',
          options: {'full': false, 'start': '13:30', 'duration': 80.0}, created: '2026-12-03T09:00:00Z'),
      jobJson('j_fail', 'failed', error: {
        'code': 'gpu_quota_exhausted',
        'message': 'Your Colab compute units are used up.',
        'action': 'Wait for the monthly reset or choose Kaggle in Settings.',
      }),
      jobJson('j_run', 'dubbing', running: true, file: '/v/Show.S01E02.mkv',
          eta: {'percent': 42, 'eta_s': 610, 'stage': 'dubbing'}),
    ]);
    await pumpQueue(tester, api: api, desktop: desktop);

    expect(find.text('In progress (1)'), findsOneWidget);
    expect(find.text('Finished (2)'), findsOneWidget);
    expect(text(tester, 'title-j_done'), 'Hajime no Ippo sample · 13:30–14:50');
    expect(text(tester, 'title-j_run'), 'Show · S01E02');
    expect(find.byWidgetPredicate((w) => w is MacosTooltip && w.message == 'Hajime_no_Ippo_sample.mkv'), findsOneWidget);
    expect(text(tester, 'where-j_run'), 'Running on your Colab');
    expect(text(tester, 'where-j_done'), 'Dubbed on Colab');
    expect(find.textContaining('GPU: colab'), findsNothing);
    final d = text(tester, 'details-j_run');
    expect(d, contains('Dubbing voices'));
    expect(d, contains('42 %'));
    expect(d, contains('about 10 min left'));
    expect(tester.widget<ProgressBar>(find.byKey(const Key('bar-j_run'))).value, 42);

    expect(find.text('Your Colab compute units are used up.'), findsOneWidget);
    expect(find.text('What to do: Wait for the monthly reset or choose Kaggle in Settings.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.byKey(const Key('remove-j_run')), findsNothing); // running: cancel first

    await tester.tap(find.byKey(const Key('finder-j_done')));
    await tester.tap(find.byKey(const Key('open-j_done')));
    expect(desktop.calls, ['finder /out/Ep1 [EN dub].mkv', 'open /out/Ep1 [EN dub].mkv']);

    await tester.tap(find.byKey(const Key('section-finished'))); // collapse
    await settle(tester);
    expect(find.byKey(const Key('job-j_done')), findsNothing);
    await tester.tap(find.byKey(const Key('section-finished')));
    await settle(tester);
    expect(find.byKey(const Key('job-j_done')), findsOneWidget);
  });

  testWidgets('remove one job, then clear finished', (tester) async {
    final api = FakeEngineApi([
      jobJson('j_a', 'done', output: '/o/a.mkv'),
      jobJson('j_b', 'failed', error: {'code': 'cancelled', 'message': 'You cancelled this job.', 'action': ''}),
      jobJson('j_c', 'done', output: '/o/c.mkv'),
      jobJson('j_q', 'queued'),
    ]);
    await pumpQueue(tester, api: api);
    await tester.tap(find.byKey(const Key('remove-j_a')));
    await settle(tester);
    expect(api.calls, contains('delete j_a'));
    expect(find.byKey(const Key('job-j_a')), findsNothing);
    await tester.tap(find.byKey(const Key('clear-finished')));
    await settle(tester);
    expect(api.calls.where((c) => c.startsWith('delete')), ['delete j_a', 'delete j_b', 'delete j_c']);
    expect(find.text('Finished (0)'), findsOneWidget);
    expect(find.byKey(const Key('job-j_q')), findsOneWidget); // not finished: kept
  });

  testWidgets('failed: red "Failed" with an icon, plain words, Show log and Remove', (tester) async {
    final api = FakeEngineApi([
      jobJson('j_f', 'failed', error: {'code': 'gpu_quota_exhausted', 'message': 'Your Colab compute units are used up.',
          'action': 'Kaggle can run it instead: add it in Settings → Where voices are made, then press Try again.'}),
    ])..logs['j_f'] = '== prepare\nTraceback: boom\n';
    await pumpQueue(tester, api: api);
    expect(find.text('Failed'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('state-badge')), matching: find.byType(MacosIcon)), findsOneWidget);
    expect(find.byKey(const Key('error-j_f')), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.byKey(const Key('remove-j_f')), findsOneWidget);
    await tester.tap(find.byKey(const Key('log-j_f')));
    await settle(tester);
    expect(api.calls, contains('log j_f'));
    expect(find.textContaining('Traceback: boom'), findsOneWidget);
    await tester.tap(find.byKey(const Key('log-close')));
    await settle(tester);
    expect(find.byKey(const Key('log-text')), findsNothing);
  });

  testWidgets('pick videos → Dub sends GPU, fallbacks, quality and output folder', (tester) async {
    final api = FakeEngineApi([]);
    api.colabAccount = 'me@example.com'; // a GPU that can run (else: Finish setup)
    final desktop = FakeDesktop(picked: ['/v/A.mkv', '/v/B.mp4', '/v/notes.txt']);
    await pumpQueue(tester, api: api, desktop: desktop, prefs: {
      'output_dir': '/Users/me/Dubbed',
      'gpu_order': ['kaggle', 'colab'],
      'quality': 'high',
    });

    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    expect(find.text('A'), findsOneWidget); // the clean title (the file name on hover)
    expect(find.text('1 file(s) skipped: not a video.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(api.lastCreate, {
      'files': ['/v/A.mkv', '/v/B.mp4'],
      'output_dir': '/Users/me/Dubbed',
      'options': {'series': 'New Show', 'gpu': 'kaggle', 'quality': 'high', 'gpu_fallback': ['colab']},
      'start': true,
    });
    expect(find.byKey(const Key('job-j_new0')), findsOneWidget);
    expect(find.text('Dub 2 videos'), findsNothing);
  });

  testWidgets('a clip sends start + duration', (tester) async {
    final api = FakeEngineApi([]);
    await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/Ippo.mkv']));
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    await pickMenu(tester, 'clip-0', 'clip');
    await tester.enterText(find.byKey(const Key('clip-start-0')), '13:30');
    await tester.enterText(find.byKey(const Key('clip-end-0')), '80');
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(api.lastCreate!['options'], containsPair('start', '13:30'));
    expect(api.lastCreate!['options'], containsPair('duration', 80.0));
  });

  testWidgets('events: chunk part x of y; state events refresh the job; unknown jobs appear', (tester) async {
    final events = FakeEvents();
    final api = FakeEngineApi([jobJson('j_1', 'dubbing', running: true, eta: {'percent': 60, 'eta_s': 300})]);
    await pumpQueue(tester, api: api, events: events);

    events.emit({'type': 'progress', 'job': 'j_1', 'stage': 'dubbing', 'chunk': 0, 'chunks': 2});
    await settle(tester);
    expect(text(tester, 'details-j_1'), contains('part 1 of 2'));

    api.jobs['j_1']!
      ..['state'] = 'done'
      ..['running'] = false
      ..['output'] = '/out/x.mkv';
    events.emit({'type': 'state', 'job': 'j_1', 'state': 'done', 'previous': 'evaluating'});
    await settle(tester);
    expect(find.byKey(const Key('finder-j_1')), findsOneWidget);
    expect(find.text('Finished (1)'), findsOneWidget);

    api.jobs['j_other'] = jobJson('j_other', 'preparing', running: true, file: '/v/Other.mkv');
    events.emit({'type': 'state', 'job': 'j_other', 'state': 'preparing'});
    await settle(tester);
    expect(find.byKey(const Key('job-j_other')), findsOneWidget);
  });

  testWidgets('pause, resume and cancel call the API', (tester) async {
    final api = FakeEngineApi([jobJson('j_1', 'preparing', running: true)]);
    await pumpQueue(tester, api: api);
    await tester.tap(find.byKey(const Key('pause-j_1')));
    await settle(tester);
    expect(find.text('Paused'), findsOneWidget); // once: the badge
    expect(text(tester, 'where-j_1'), 'Resume continues on your Colab');
    await tester.tap(find.byKey(const Key('resume-j_1')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('cancel-j_1')));
    await settle(tester);
    expect(api.calls.where((c) => !c.startsWith('list') && !c.startsWith('get')),
        ['pause j_1', 'resume j_1', 'cancel j_1']);
    expect(find.text('Cancelled'), findsOneWidget); // not "Failed", no red box
    expect(text(tester, 'where-j_1'), 'You cancelled this dub');
    expect(find.byKey(const Key('error-j_1')), findsNothing);
    expect(find.byKey(const Key('remove-j_1')), findsOneWidget);
  });

  testWidgets('a rejected request shows the engine\'s message and action', (tester) async {
    final api = FakeEngineApi([])
      ..failCreate = const ApiError('video_missing', 'The video /v/A.mkv does not exist.', 'Check the file path.');
    await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/A.mkv']));
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(find.byKey(const Key('request-error')), findsOneWidget);
    expect(find.text('What to do: Check the file path.'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('dub')), matching: find.text('Dub')), findsOneWidget); // still staged
  });

  testWidgets('engine that cannot start: clear status, Dub disabled', (tester) async {
    await pumpQueue(tester,
        api: FakeEngineApi([]),
        desktop: FakeDesktop(picked: ['/v/A.mkv']),
        status: const EngineStatus(EnginePhase.failed,
            message: 'uv was not found.', action: 'Install uv or set its path in Settings → Engine.'));
    expect(find.byKey(const Key('engine-banner')), findsOneWidget);
    expect(find.text('uv was not found.'), findsOneWidget);
    expect(find.text('Restart engine'), findsOneWidget);
    expect(find.text('The engine is starting…'), findsNothing); // it is not starting: the banner says why
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    expect(tester.widget<AppButton>(find.byKey(const Key('dub'))).onPressed, isNull);
  });
}

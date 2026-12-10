import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/features/queue/application/queue_controller.dart';
import 'package:aidub_studio/features/queue/presentation/queue_screen.dart';
import 'package:aidub_studio/features/settings/presentation/settings_screen.dart';
import 'package:aidub_studio/features/shell/background_controller.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;

import 'fakes.dart';
import 'm7d_test.dart' show pumpAt;
import 'queue_screen_test.dart' show fakeScope, settle, text;

/// M8c: app lifecycle and resilience at 1000×680 — the menu bar / tray, closing and quitting while dubbing,
/// notifications on failure, jobs waiting for the internet / disk / battery, "Paused · Resume" after a crash,
/// "Uploading part 2 of 9", and the two settings.
void main() {
  Map<String, dynamic> dubbing(String id, {Map<String, dynamic>? progress, String file = '/v/Grand Blue S01E01.mkv'}) =>
      jobJson(id, 'dubbing', running: true, file: file, progress: progress, eta: {'percent': 42, 'eta_s': 600});

  /// A button that asks the quit question like Cmd-Q does; the answer lands in [out].
  Widget quitButton(List<bool> out) => Consumer(
      builder: (context, ref, _) => CupertinoButton(
          key: const Key('ask-quit'),
          onPressed: () async => out.add(await ref.read(backgroundControllerProvider).confirmQuit(context: context)),
          child: const Text('quit')));

  group('menu bar / tray', () {
    testWidgets('while a job works: keep running on close, one line per job, Pause all; nothing busy: hidden',
        (tester) async {
      final api = FakeEngineApi([
        dubbing('j_a', progress: {'activity': {'kind': 'uploading', 'part': 2, 'of': 9}})
          ..['activity'] = {'kind': 'uploading', 'part': 2, 'of': 9},
        jobJson('j_w', 'paused', file: '/v/Haikyuu 01.mkv')..['resume_reason'] = 'internet',
        jobJson('j_done', 'done', output: '/o.mkv'),
      ]);
      final host = FakeBackgroundHost();
      final scope = await fakeScope(api: api, background: host);
      await pumpAt(tester, Column(children: [const Expanded(child: QueueView()), quitButton([])]), scope);
      final c = ProviderScope.containerOf(tester.element(find.byType(QueueView)));
      c.read(backgroundControllerProvider);
      await settle(tester);
      expect(host.keepOnClose, isTrue);
      expect(host.trayVisible, isTrue);
      expect(host.canPause, isTrue);
      expect(host.lines, ['Grand Blue · S01E01 — Uploading part 2 of 9', 'Haikyuu 01 — Waiting for internet…']);

      host.tap('pauseAll');
      await settle(tester);
      expect(api.pausedAll, 1);
      expect(host.keepOnClose, isFalse); // nothing works any more: closing the window quits
      expect(host.trayVisible, isFalse);

      host.windowVisible = false;
      host.tap('open');
      await settle(tester);
      expect(host.windowVisible, isTrue);
    });

    testWidgets('Quit while dubbing asks; "Keep running in the background" hides the window instead', (tester) async {
      final api = FakeEngineApi([dubbing('j_a')]);
      final host = FakeBackgroundHost();
      final out = <bool>[];
      await pumpAt(tester, Column(children: [const Expanded(child: QueueView()), quitButton(out)]),
          await fakeScope(api: api, background: host));
      await tester.tap(find.byKey(const Key('ask-quit')));
      await settle(tester);
      expect(find.text('Kodama is still dubbing'), findsOneWidget);
      expect(find.text('Keep running in the background'), findsOneWidget);
      expect(find.text('Pause and quit'), findsOneWidget);
      await tester.tap(find.byKey(const Key('quit-keep')));
      await settle(tester);
      expect(out, [false]);
      expect(host.windowVisible, isFalse);
      expect(api.pausedAll, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('"Pause and quit" pauses every job first, then quits; nothing busy quits without asking',
        (tester) async {
      final api = FakeEngineApi([dubbing('j_a'), dubbing('j_b', file: '/v/Digimon 05.mkv')]);
      final out = <bool>[];
      await pumpAt(tester, Column(children: [const Expanded(child: QueueView()), quitButton(out)]),
          await fakeScope(api: api));
      await tester.tap(find.byKey(const Key('ask-quit')));
      await settle(tester);
      expect(find.text('Kodama is still dubbing 2 videos'), findsOneWidget);
      await tester.tap(find.byKey(const Key('quit-pause')));
      await settle(tester);
      expect(out, [true]);
      expect(api.pausedAll, 1);
      await tester.tap(find.byKey(const Key('ask-quit')));
      await settle(tester);
      expect(out, [true, true]); // all paused now: no question
      expect(find.text('Kodama is still dubbing'), findsNothing);
    });
  });

  group('Library: waits and transfers', () {
    testWidgets('waiting for internet / disk / battery: blue Waiting, plain words; disk offers Free up space',
        (tester) async {
      final api = FakeEngineApi([
        jobJson('j_net', 'paused', file: '/v/Ep 1.mkv')..['resume_reason'] = 'internet',
        jobJson('j_disk', 'paused', file: '/v/Ep 2.mkv')..['resume_reason'] = 'disk',
        jobJson('j_bat', 'paused', file: '/v/Ep 3.mkv')..['resume_reason'] = 'battery',
      ]);
      await pumpAt(tester, const QueueView(), await fakeScope(api: api));
      expect(find.text('Waiting'), findsNWidgets(3));
      expect(text(tester, 'where-j_net'), startsWith('Waiting for internet…'));
      expect(text(tester, 'where-j_disk'), startsWith('Paused: the disk is almost full'));
      expect(text(tester, 'where-j_bat'), contains('charging'));
      expect(find.byKey(const Key('free-space-j_disk')), findsOneWidget);
      expect(find.byKey(const Key('free-space-j_net')), findsNothing);
      expect(find.byKey(const Key('resume-j_net')), findsOneWidget); // the user can always go on now
      expect(tester.takeException(), isNull);
    });

    testWidgets('after a crash with "Resume automatically" off: Paused · Resume, from the last finished step',
        (tester) async {
      final api = FakeEngineApi([jobJson('j_r', 'paused', file: '/v/Ep 1.mkv')..['resume_reason'] = 'restart']);
      await pumpAt(tester, const QueueView(), await fakeScope(api: api));
      expect(find.text('Paused'), findsOneWidget);
      expect(text(tester, 'where-j_r'), contains('Resume continues from the last finished step'));
      await tester.tap(find.byKey(const Key('resume-j_r')));
      await settle(tester);
      expect(api.calls, contains('resume j_r'));
    });

    testWidgets('a long video shows "Uploading part 2 of 9" while the GPU works on part 1', (tester) async {
      final api = FakeEngineApi([
        dubbing('j_long')..['activity'] = {'kind': 'uploading', 'part': 2, 'of': 9},
        dubbing('j_one', file: '/v/Movie.mkv')..['activity'] = {'kind': 'downloading'},
      ]);
      await pumpAt(tester, const QueueView(), await fakeScope(api: api));
      expect(text(tester, 'details-j_long'), contains('Uploading part 2 of 9'));
      expect(text(tester, 'details-j_one'), contains('Downloading the results'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failed dub is a notification (the window may be closed); a cancelled one is not', (tester) async {
      final api = FakeEngineApi([dubbing('j_a')]);
      final events = FakeEvents();
      final n = FakeNotifications(state: 'granted');
      await pumpAt(tester, const QueueView(), await fakeScope(api: api, events: events, notifications: n));
      events.emit({'type': 'error', 'job': 'j_a', 'error': {'code': 'gpu_run_lost', 'message': 'Colab stopped.', 'action': 'x'}});
      await settle(tester);
      expect(n.shown, [('Dub stopped', 'Grand Blue · S01E01: Colab stopped.')]);
      events.emit({'type': 'error', 'job': 'j_a', 'error': {'code': 'cancelled', 'message': 'You cancelled.', 'action': 'x'}});
      await settle(tester);
      expect(n.shown, hasLength(1));
    });
  });

  testWidgets('Settings → General: Resume automatically on start (on), Pause on low battery (off)', (tester) async {
    final api = FakeEngineApi([]);
    await pumpAt(tester, const SettingsView(), await fakeScope(api: api));
    await tester.scrollUntilVisible(find.byKey(const Key('battery-pause')), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Resume automatically on start'), findsOneWidget);
    expect(find.text('Pause when the battery is below 20 % and not charging'), findsOneWidget);
    await tester.tap(find.byKey(const Key('battery-pause')));
    await settle(tester);
    expect(api.life.batteryPause, isTrue);
    await tester.tap(find.byKey(const Key('resume-on-start')));
    await settle(tester);
    expect(api.life.resumeOnStart, isFalse);
    expect(tester.takeException(), isNull);
  });

  test('the job line in the menu', () {
    final v = JobView(Job.fromJson(dubbing('j')));
    expect(BackgroundController.line(v), startsWith('Grand Blue · S01E01 — '));
    expect(BackgroundController.line(v), contains('42 %'));
  });
}

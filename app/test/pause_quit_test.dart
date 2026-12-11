import 'package:kodama/core/api/models.dart';
import 'package:kodama/features/queue/application/queue_controller.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:kodama/features/shell/background_controller.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;

import 'fakes.dart';
import 'm7d_test.dart' show pumpAt;
import 'queue_screen_test.dart' show fakeScope, settle, text;

/// Status warnings follow the job's state, low disk says how much space it needs, a stopped re-dub of fixes keeps
/// the finished dub, raw exception names never show, and the quit question (only Cmd-Q / Quit) with its new words.
void main() {
  Map<String, dynamic> dubbing(String id, {String file = '/v/Grand Blue S01E01.mkv'}) =>
      jobJson(id, 'dubbing', running: true, file: file, eta: {'percent': 42, 'eta_s': 600});

  Widget quitButton(List<bool> out) => Consumer(
      builder: (context, ref, _) => CupertinoButton(
          key: const Key('ask-quit'),
          onPressed: () async => out.add(await ref.read(backgroundControllerProvider).confirmQuit(context: context)),
          child: const Text('quit')));

  testWidgets('low disk: how much space it needs + Free up space…; gone at once when it goes on by itself',
      (tester) async {
    final api = FakeEngineApi([
      jobJson('j_disk', 'paused', file: '/v/Ep 2.mkv')
        ..['resume_reason'] = 'disk'
        ..['disk_need_gb'] = 3,
    ]);
    final events = FakeEvents();
    final notes = FakeNotifications();
    final host = FakeBackgroundHost();
    await pumpAt(tester, const QueueView(),
        await fakeScope(api: api, events: events, notifications: notes, background: host));
    final c = ProviderScope.containerOf(tester.element(find.byType(QueueView)));
    c.read(backgroundControllerProvider);
    await settle(tester);
    expect(text(tester, 'where-j_disk'), 'Paused: needs about 3 GB more free space.');
    expect(find.text('Free up space…'), findsOneWidget);
    expect(host.lines.single, contains('Paused: needs about 3 GB more space'));

    // the engine resumes it by itself: the warning goes everywhere, and nothing is said about it
    api.jobs['j_disk'] = jobJson('j_disk', 'preparing', running: true, file: '/v/Ep 2.mkv');
    events.emit({'type': 'state', 'job': 'j_disk', 'state': 'preparing', 'from': 'paused'});
    events.emit({'type': 'resumed', 'job': 'j_disk', 'reason': 'disk', 'message': 'Ep 2: continues now.'});
    await settle(tester);
    expect(text(tester, 'where-j_disk'), isNot(contains('free space')));
    expect(find.text('Free up space…'), findsNothing);
    expect(host.lines.single, isNot(contains('space')));
    expect(notes.shown, isEmpty);
  });

  testWidgets('a warning said in one state ends with that state (card)', (tester) async {
    final api = FakeEngineApi([dubbing('j_a')]);
    final events = FakeEvents();
    await pumpAt(tester, const QueueView(), await fakeScope(api: api, events: events));
    events.emit({'type': 'warning', 'job': 'j_a', 'message': 'The disk is almost full.'});
    await settle(tester);
    expect(find.textContaining('The disk is almost full.'), findsOneWidget);
    api.jobs['j_a'] = jobJson('j_a', 'assembling', running: true, file: '/v/Grand Blue S01E01.mkv');
    events.emit({'type': 'state', 'job': 'j_a', 'state': 'assembling', 'from': 'dubbing'});
    await settle(tester);
    expect(find.textContaining('The disk is almost full.'), findsNothing);
    final c = ProviderScope.containerOf(tester.element(find.byType(QueueView)));
    expect(c.read(queueProvider).jobs.single.warning, isNull);
  });

  testWidgets('a stopped re-dub of fixes: still Done with Watch & review, "Re-dub of 6 fixes stopped" + Resume',
      (tester) async {
    final api = FakeEngineApi([
      jobJson('j_d', 'done', output: '/o/Digimon [EN dub].mkv', file: '/v/Digimon 01.mkv')
        ..['redub_stopped'] = {'fixes': 6, 'line_ids': [1, 2], 'cancelled': false},
    ]);
    await pumpAt(tester, const QueueView(), await fakeScope(api: api));
    expect(find.text('Done'), findsOneWidget);
    expect(find.byKey(const Key('review-j_d')), findsOneWidget);
    expect(text(tester, 'redub-stopped-j_d'), startsWith('Re-dub of 6 fixes stopped'));
    expect(find.text('Failed'), findsNothing);
    await tester.tap(find.byKey(const Key('resume-redub-j_d')));
    await settle(tester);
    expect(api.calls, contains('resume j_d'));
  });

  test('Job reads redub_stopped, disk_need_gb and "Reusing saved work…"', () {
    final j = Job.fromJson(jobJson('j', 'queued')
      ..['redub_stopped'] = {'fixes': 1, 'cancelled': true}
      ..['disk_need_gb'] = 2
      ..['activity'] = {'kind': 'reusing'});
    expect(j.redubStopped!.text, 'Re-dub of 1 fix stopped');
    expect(j.redubStopped!.cancelled, isTrue);
    expect(j.diskNeedGb, 2);
    expect(j.activity!.text, 'Reusing saved work…');
  });

  testWidgets('quit question: new words in regular weight; each button acts once, no loop', (tester) async {
    final api = FakeEngineApi([dubbing('j_a'), dubbing('j_b', file: '/v/Digimon 05.mkv')]);
    final host = FakeBackgroundHost();
    final out = <bool>[];
    await pumpAt(tester, Column(children: [const Expanded(child: QueueView()), quitButton(out)]),
        await fakeScope(api: api, background: host));
    await tester.tap(find.byKey(const Key('ask-quit')));
    await settle(tester);
    expect(find.text('Kodama is dubbing 2 videos'), findsOneWidget);
    expect(find.text('Keep it running in the menu bar, or pause and quit. Nothing is lost; Resume continues where it '
        'stopped.'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('quit-text'))).style!.fontWeight, FontWeight.w400);
    await tester.tap(find.byKey(const Key('quit-keep')));
    await settle(tester);
    expect(out, [false]); // not quitting, the window hidden, the jobs untouched
    expect(host.windowVisible, isFalse);
    expect(find.byKey(const Key('quit-title')), findsNothing); // the question does not come back
    expect(api.pausedAll, 0);
    await tester.tap(find.byKey(const Key('ask-quit')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('quit-pause')));
    await settle(tester);
    expect(out, [false, true]);
    expect(api.pausedAll, 1);
    expect(find.byKey(const Key('quit-title')), findsNothing);
  });

  testWidgets('closing the window (✕) asks nothing: the jobs go on and the menu bar stays', (tester) async {
    final api = FakeEngineApi([dubbing('j_a')]);
    final host = FakeBackgroundHost();
    await pumpAt(tester, const QueueView(), await fakeScope(api: api, background: host));
    final c = ProviderScope.containerOf(tester.element(find.byType(QueueView)));
    c.read(backgroundControllerProvider);
    await settle(tester);
    expect(host.keepOnClose, isTrue); // the window side (MainFlutterWindow.performClose) only hides
    expect(host.trayVisible, isTrue);
    expect(find.byKey(const Key('quit-title')), findsNothing);
    expect(api.pausedAll, 0);
  });
}

// M7d part 2: "This computer" as a GPU (only when the hardware check passes, download explained first, never
// forced), wizard defaults from the hardware check, the pre-flight with language-model limits, jobs that wait for a
// quota reset and continue by themselves, notifications asked once. Every screen at 1000×680.
import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/platform/recommend.dart';
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:kodama/features/setup/presentation/setup_wizard.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import 'package:kodama/core/ui/tick_box.dart';

import 'fakes.dart';
import 'm7d_test.dart' show minSize, pumpAt, scrollTo;
import 'queue_screen_test.dart' show fakeScope, settle, text;

Future<void> pumpWizardAt(WidgetTester tester, List<Override> scope) async {
  await tester.binding.setSurfaceSize(minSize);
  final router = GoRouter(initialLocation: '/setup', routes: [
    GoRoute(path: '/setup', builder: (c, s) => const SetupWizard()),
    GoRoute(path: '/library', builder: (c, s) => const Text('LIBRARY')),
  ]);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: scope,
    child: MacosApp.router(routerConfig: router, debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
}

Future<void> next(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('next')));
  await settle(tester);
}

List<String> order(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(SetupWizard))).read(prefsProvider).gpuOrder;

void main() {
  test('recommendation from the hardware check', () {
    final m1 = recommend(FakeEngineApi([]).sys);
    expect(m1.localOffered, isFalse);
    expect(m1.localReason, startsWith('This Mac has 8 GB of memory'));
    expect(m1.gpuOrder, ['colab']); // v1.0.3: Colab ticked; Kaggle once a token is added
    expect(m1.localLlmOk, isFalse);
    expect(m1.localLlmReason, contains('8 GB'));
    final pc = recommend(SystemInfo.fromJson(capableSystem('cuda')));
    expect(pc.gpuOrder.first, 'local');
    expect(pc.gpuWhy, contains('RTX 4070'));
    expect(pc.localLlmOk, isTrue);
    final m2 = recommend(SystemInfo.fromJson(capableSystem('mps')));
    expect(m2.localOffered, isTrue);
    expect(m2.gpuOrder, isNot(contains('local'))); // offered, never put first by itself (slow)
    expect(m2.gpuWhy, contains('slowly'));
  });

  test('reset times in the user\'s clock', () {
    final now = DateTime(2026, 12, 5, 14);
    expect(whenText(DateTime(2026, 12, 5, 23, 5), now: now), '23:05');
    expect(whenText(DateTime(2026, 12, 6, 9), now: now), 'tomorrow 09:00');
    expect(whenText(DateTime(2026, 12, 7, 5, 30), now: now), 'Monday 05:30');
    expect(whenText(DateTime(2027, 1, 1, 5, 30), now: now), '1 Jan 05:30');
  });

  testWidgets('wizard on an NVIDIA PC: This PC suggested first; the download is explained, then asked', (tester) async {
    final api = FakeEngineApi([])..sys = SystemInfo.fromJson(capableSystem('cuda'));
    await pumpWizardAt(tester, await fakeScope(api: api));
    expect(text(tester, 'scan-Graphics'), contains('can make the voices'));
    await next(tester);
    expect(order(tester), ['local', 'colab']); // the suggestion, once
    expect(text(tester, 'gpu-why'), contains('no quota'));
    expect(text(tester, 'gpu-desc-local'), contains('downloaded automatically after you approve'));
    // the voice tools: nothing is downloaded until the user agrees to the explained size
    await scrollTo(tester, 'local-download');
    await tester.tap(find.byKey(const Key('local-download')));
    await settle(tester);
    expect(find.byKey(const Key('local-explain')), findsOneWidget);
    expect(find.textContaining('PyTorch'), findsWidgets);
    await tester.tap(find.byKey(const Key('local-explain-later')));
    await settle(tester);
    expect(api.installs, 0);
    await tester.tap(find.byKey(const Key('local-download')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('local-explain-ok')));
    await settle(tester);
    expect(api.installs, 1);
    expect(find.byKey(const Key('local-progress')), findsOneWidget);
    expect(find.textContaining('Downloading PyTorch (step 2 of 5)'), findsOneWidget);
    // never forced: Colab can be made the default instead
    await tester.ensureVisible(find.byKey(const Key('gpu-up-colab')));
    await tester.tap(find.byKey(const Key('gpu-up-colab')));
    await settle(tester);
    expect(order(tester), ['colab', 'local']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wizard on a 16 GB Apple silicon Mac: This Mac offered (experimental), not chosen by itself', (tester) async {
    final api = FakeEngineApi([])..sys = SystemInfo.fromJson(capableSystem('mps'));
    await pumpWizardAt(tester, await fakeScope(api: api));
    await next(tester);
    expect(order(tester), ['colab']);
    expect(find.byKey(const Key('gpu-row-local')), findsOneWidget);
    expect(text(tester, 'gpu-desc-local'), contains('experimental, slower than Colab'));
    await tester.tap(find.byKey(const Key('gpu-on-local')));
    await settle(tester);
    expect(order(tester), ['colab', 'local']); // the user's choice
    expect(find.byKey(const Key('local-download')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wizard on the 8 GB M1: This Mac greyed out with the reason; models on this Mac greyed out', (tester) async {
    final api = FakeEngineApi([]);
    await pumpWizardAt(tester, await fakeScope(api: api));
    await next(tester);
    // v1.0.3: listed, greyed out, with the reason
    expect(tester.widget<TickBox>(find.byKey(const Key('gpu-on-local'))).onChanged, isNull);
    expect(text(tester, 'gpu-local-reason'), startsWith('This Mac has 8 GB of memory'));
    await next(tester);
    expect(find.text('Free cloud models (suggested)'), findsOneWidget);
    expect(text(tester, 'llm-plan-note'), startsWith('Suggested: free keys from Google'));
    expect(text(tester, 'llm-local-reason'), contains('this Mac has 8 GB'));
    await tester.tap(find.byKey(const Key('llm-plan-local')));
    await settle(tester);
    expect(text(tester, 'llm-plan-note'), startsWith('Suggested')); // disabled: nothing changed
    expect(tester.takeException(), isNull);
  });

  testWidgets('Run setup again keeps the user\'s own order', (tester) async {
    final api = FakeEngineApi([])..sys = SystemInfo.fromJson(capableSystem('cuda'));
    await pumpWizardAt(tester, await fakeScope(api: api, prefs: {'setup_done': true, 'gpu_order': ['kaggle']}));
    await next(tester);
    expect(order(tester), ['kaggle']);
  });

  testWidgets('Settings: This computer when offered; ready → Remove', (tester) async {
    final api = FakeEngineApi([])..sys = SystemInfo.fromJson(capableSystem('cuda', state: 'ready'));
    await pumpAt(tester, const SettingsView(initialTab: 1), await fakeScope(api: api, prefs: {'gpu_order': ['local', 'colab']}),
        size: const Size(1000, 4000)); // the minimum width; the list is long
    await scrollTo(tester, 'gpu-row-local');
    expect(find.byKey(const Key('gpu-role-local')), findsOneWidget);
    expect(find.byKey(const Key('local-ready')), findsOneWidget);
    await tester.tap(find.byKey(const Key('local-remove')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('local-remove-ok')));
    await settle(tester);
    expect(api.removes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings on the 8 GB M1: This computer greyed out with the reason', (tester) async {
    final m1 = FakeEngineApi([]);
    await pumpAt(tester, const SettingsView(initialTab: 1), await fakeScope(api: m1, prefs: {'gpu_order': ['colab']}),
        size: const Size(1000, 4000));
    expect(find.byKey(const Key('gpu-row-local')), findsOneWidget);
    await scrollTo(tester, 'gpu-local-reason');
    expect(text(tester, 'gpu-local-reason'), startsWith('This Mac has 8 GB of memory'));
    expect(tester.widget<TickBox>(find.byKey(const Key('gpu-on-local'))).onChanged, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('library: waiting for a reset, partial + continues later, the pre-flight when not all fits',
      (tester) async {
    final reset = DateTime.now().add(const Duration(hours: 3));
    final ts = reset.millisecondsSinceEpoch / 1000;
    final api = FakeEngineApi([
      jobJson('j_wait', 'paused', file: '/v/Episode 05.mkv')
        ..['resume_at'] = ts
        ..['resume_reason'] = 'llm',
      jobJson('j_part', 'partial', file: '/v/Episode 06.mkv', gpu: 'kaggle', output: '/out/Episode 06 (partial).mkv')
        ..['resume_at'] = ts
        ..['resume_reason'] = 'gpu',
      jobJson('j_new', 'queued', file: '/v/Episode 07.mkv'),
    ]);
    api.preflights['j_new'] = const Preflight(
        summary: 'About 15 of 23 min can be dubbed today; the rest continues automatically after 01:00.',
        limitedBy: 'gpu');
    await pumpAt(tester, const QueueView(), await fakeScope(api: api));
    final when = whenText(reset);
    expect(text(tester, 'where-j_wait'), 'Waiting for the language model\'s daily limit to reset: continues by itself '
        'after $when');
    expect(find.descendant(of: find.byKey(const Key('job-j_wait')), matching: find.text('Waiting')), findsOneWidget);
    expect(text(tester, 'where-j_part'), contains('watch what is done'));
    expect(text(tester, 'where-j_part'), contains('the Kaggle quota resets'));
    expect(find.byKey(const Key('review-j_part')), findsOneWidget); // partial results stay watchable
    expect(text(tester, 'preflight-j_new'), startsWith('About 15 of 23 min can be dubbed today'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('notifications: explained and asked once after the first Dub; resumed + finished notify', (tester) async {
    final api = FakeEngineApi([jobJson('j_1', 'paused', file: '/v/Episode 05.mkv')]);
    final events = FakeEvents();
    final n = FakeNotifications(state: 'not_asked');
    final scope = await fakeScope(api: api, events: events, desktop: FakeDesktop(picked: ['/v/A.mkv']), notifications: n);
    await pumpAt(tester, const QueueView(), scope);
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(find.byKey(const Key('explain-notifications')), findsOneWidget);
    await tester.tap(find.byKey(const Key('explain-notifications-ok')));
    await settle(tester);
    expect(n.requests, 1);
    // a second dub: no screen, no question
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(find.byKey(const Key('explain-notifications')), findsNothing);
    expect(n.requests, 1);

    events.emit({'type': 'resumed', 'job': 'j_1', 'reason': 'llm', 'message': 'Episode 05: continues now.'});
    await settle(tester);
    events.emit({'type': 'finished', 'job': 'j_1', 'output': '/out/x.mkv', 'partial': false});
    await settle(tester);
    expect(n.shown, [('Kodama', 'Episode 05: continues now.'), ('Dub finished', 'Episode 05 is dubbed.')]);
  });

  testWidgets('notifications refused: asked once, nothing else changes', (tester) async {
    final n = FakeNotifications(state: 'not_asked', grant: false);
    final scope = await fakeScope(api: FakeEngineApi([]), desktop: FakeDesktop(picked: ['/v/A.mkv']), notifications: n);
    await pumpAt(tester, const QueueView(), scope);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      if (i == 0) {
        await tester.tap(find.byKey(const Key('explain-notifications-later')));
        await settle(tester);
      }
    }
    expect(n.requests, 0);
    expect(find.byKey(const Key('explain-notifications')), findsNothing);
  });
}

import 'dart:io' show sleep;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kodama/app/router.dart' show rootNavigatorKey;
import 'package:kodama/core/api/models.dart';
import 'package:kodama/features/queue/application/queue_controller.dart';
import 'package:kodama/features/review/application/review_controller.dart';
import 'package:kodama/features/shell/background_controller.dart';
import 'package:kodama/features/shell/choice_banner.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle;
import 'review_helpers.dart' show tab;
import 'watch_review_test.dart' show pump;

/// The best-model question asked wherever the user is (Watch & review's banner, a banner on other screens, a
/// notification + Dock bounce when the window is closed or behind, the menu-bar line), friendly model names, the
/// answer clearing the orange warning at once; re-dubs of fixes on a finished dub (Library card, Fixes tab with
/// "Re-dubbing…", locked lines, "Apply when this finishes").
void main() {
  final reset = DateTime.now().add(const Duration(hours: 2));
  Map<String, dynamic> choice() => {
        'step': 'dub script',
        'best': 'gemini-3.8-flash',
        'best_grade': 'best',
        'next': {'provider': 'groq', 'label': 'groq/openai/gpt-oss-120b', 'grade': 'good'},
        'others': <Object>[],
        'reset_at': reset.millisecondsSinceEpoch ~/ 1000,
        'policy': 'ask',
        'reason': 'daily_limit',
        'reason_text': "Google Gemini's free daily limit is used up",
      };
  Map<String, dynamic> asks(Map<String, dynamic> j) => j
    ..['state'] = 'paused'
    ..['resume_reason'] = 'llm_choice'
    ..['resume_at'] = reset.millisecondsSinceEpoch ~/ 1000
    ..['redub_fixes'] = 6
    ..['llm_choice'] = choice();

  test('model ids are shown as people say them', () {
    expect(modelName('groq/openai/gpt-oss-120b'), 'GPT-OSS 120B on Groq');
    expect(modelName('gemini-3.8-flash'), 'Gemini 3.8 Flash');
    expect(modelName('gemini-3.8-flash-lite'), 'Gemini 3.8 Flash Lite');
    expect(modelName('claude-sonnet-5-5'), 'Claude Sonnet 5.5');
    expect(modelName('openai/gpt-4o'), 'GPT-4o');
    expect(modelName('groq/llama-3.3-70b-versatile'), 'Llama 3.3 70B Versatile on Groq');
    expect(modelName('openrouter/gpt-oss-120b:free'), 'GPT-OSS 120B on OpenRouter');
    expect(modelName(null), 'the best model');
    expect(modelName('the best model'), 'the best model');
  });

  test('v1.0.4 countdown: minutes and seconds to the next model, "now" at zero, nothing when it only waits', () {
    final at = DateTime(2026, 12, 12, 13, 5);
    final c = LlmChoice.fromJson({...choice(), 'continue_at': at.millisecondsSinceEpoch ~/ 1000});
    expect(c.continueAt, at);
    expect(countdownText(c, now: at.subtract(const Duration(minutes: 4, seconds: 32))),
        'Continuing with GPT-OSS 120B on Groq in 4:32');
    expect(countdownText(c, now: at.subtract(const Duration(seconds: 9))), 'Continuing with GPT-OSS 120B on Groq in 0:09');
    expect(countdownText(c, now: at.add(const Duration(seconds: 3))), 'Continuing with GPT-OSS 120B on Groq now');
    expect(countdownText(LlmChoice.fromJson(choice())), isNull);
    final j = Job.fromJson(asks(jobJson('j_x', 'paused'))
      ..['llm_choice'] = {...choice(), 'continue_at': at.millisecondsSinceEpoch ~/ 1000});
    expect(choiceText(j, now: at.subtract(const Duration(minutes: 1))),
        "Waiting for your choice: Google Gemini's free daily limit is used up. "
        'Continuing with GPT-OSS 120B on Groq in 1:00.');
  });

  testWidgets('v1.0.4: the countdown on the banner, the card and the question; it ticks down', (tester) async {
    final soon = DateTime.now().add(const Duration(minutes: 4, seconds: 40));
    final api = FakeEngineApi([
      asks(jobJson('j_a', 'paused', file: '/v/Grand Blue S01E02.mkv'))
        ..['llm_choice'] = {...choice(), 'continue_at': soon.millisecondsSinceEpoch ~/ 1000},
    ]);
    await pumpQueue(tester, api: api);
    final card = tester.widget<Text>(find.byKey(const Key('where-j_a'))).data!;
    expect(card, matches(RegExp(r'Continuing with GPT-OSS 120B on Groq in 4:[34]\d$')));
    expect(find.byKey(const Key('choose-model-j_a')), findsOneWidget); // "… · Choose…"
    await tester.tap(find.byKey(const Key('choose-model-j_a')));
    await settle(tester);
    final q = tester.widget<Text>(find.byKey(const Key('choice-countdown'))).data!;
    expect(q, matches(RegExp(r"^If you don't choose: Continuing with GPT-OSS 120B on Groq in 4:[34]\d\.$")));
    // Wait and Continue stay
    expect(find.byKey(const Key('choice-wait')), findsOneWidget);
    expect(find.byKey(const Key('choice-continue')), findsOneWidget);
    sleep(const Duration(milliseconds: 1100)); // the countdown reads the real clock
    await tester.pump(const Duration(seconds: 1));
    expect(tester.widget<Text>(find.byKey(const Key('choice-countdown'))).data, isNot(q)); // ticks
    await tester.tap(find.byKey(const Key('choice-later')));
    await settle(tester);
  });

  testWidgets('Watch & review: the progress banner turns orange with the question; the answer clears it at once',
      (tester) async {
    final api = demoApi();
    asks(api.jobs['j_done']!);
    await pump(tester, api);
    final text = find.byKey(const Key('choice-text-j_done'));
    expect(text, findsOneWidget);
    expect(tester.widget<Text>(text).data,
        startsWith("Waiting for your choice: Google Gemini's free daily limit is used up. Continues by itself "));
    expect(find.textContaining('Preparing the script'), findsNothing);
    expect(find.byKey(const Key('redub-banner')), findsNothing);
    await tester.tap(find.byKey(const Key('choice-open-j_done')));
    await settle(tester);
    expect(find.text('Continue with GPT-OSS 120B on Groq (Good)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('choice-continue')));
    await settle(tester);
    expect(api.calls, contains('llm-choice j_done continue'));
    expect(find.byKey(const Key('choice-banner-j_done')), findsNothing); // gone straight away
    expect(tester.takeException(), isNull);
  });

  testWidgets('other screens: a banner at the top with Choose… (not on Watch & review of that job)', (tester) async {
    final api = FakeEngineApi([asks(jobJson('j_a', 'paused', file: '/v/Grand Blue S01E02.mkv'))]);
    final scope = await fakeScope(api: api);
    await tester.binding.setSurfaceSize(const Size(1000, 680));
    await tester.pumpWidget(ProviderScope(
      overrides: scope,
      child: MacosApp(
        debugShowCheckedModeBanner: false,
        home: MacosWindow(child: Column(children: [
          const NeedsChoiceBanners(location: '/settings'),
          const NeedsChoiceBanners(key: Key('on-review'), location: '/review/j_a'),
        ])),
      ),
    ));
    await settle(tester);
    expect(find.byKey(const Key('choice-banner-j_a')), findsOneWidget); // only the Settings one
    expect(find.textContaining('Grand Blue · S01E02: Waiting for your choice'), findsOneWidget);
    await tester.tap(find.byKey(const Key('choice-open-j_a')));
    await settle(tester);
    expect(find.byKey(const Key('llm-choice')), findsOneWidget);
    await tester.tap(find.byKey(const Key('choice-wait')));
    await settle(tester);
    expect(api.calls, contains('llm-choice j_a wait'));
    expect(find.byKey(const Key('choice-banner-j_a')), findsNothing);
  });

  testWidgets('window closed or behind: a notification (its click opens the choice), a Dock bounce, the menu line',
      (tester) async {
    final api = FakeEngineApi([asks(jobJson('j_a', 'paused', file: '/v/Grand Blue S01E02.mkv'))]);
    final notes = FakeNotifications(state: 'granted');
    final host = FakeBackgroundHost();
    final scope = await fakeScope(api: api, notifications: notes, background: host);
    await tester.binding.setSurfaceSize(const Size(1000, 680));
    late ProviderContainer c;
    await tester.pumpWidget(ProviderScope(
      overrides: scope,
      child: MacosApp(
        navigatorKey: rootNavigatorKey,
        debugShowCheckedModeBanner: false,
        home: MacosWindow(child: Consumer(builder: (context, ref, _) {
          c = ProviderScope.containerOf(context);
          return const SizedBox();
        })),
      ),
    ));
    final bg = c.read(backgroundControllerProvider);
    bg.inFront = () => false; // the window is closed or another app is in front
    await c.read(queueProvider.notifier).refresh();
    await settle(tester);
    expect(notes.shown, [('Kodama needs your choice', "Grand Blue · S01E02: Google Gemini's free daily limit is used up.")]);
    expect(notes.actions, ['choice:j_a']);
    expect(notes.bounces, 1);
    expect(host.lines, ['Grand Blue · S01E02 — Needs your choice']);
    // once per question
    await c.read(queueProvider.notifier).refresh();
    await settle(tester);
    expect(notes.shown, hasLength(1));
    notes.click('choice:j_a');
    await settle(tester);
    expect(find.byKey(const Key('llm-choice')), findsOneWidget);
    expect(host.windowVisible, isTrue); // macOS brought it back on the click; Kodama never forces it
  });

  testWidgets('in front: no notification, the banners ask', (tester) async {
    final api = FakeEngineApi([asks(jobJson('j_a', 'paused'))]);
    final notes = FakeNotifications(state: 'granted');
    final scope = await fakeScope(api: api, notifications: notes, background: FakeBackgroundHost());
    late ProviderContainer c;
    await tester.pumpWidget(ProviderScope(
      overrides: scope,
      child: MacosApp(home: MacosWindow(child: Consumer(builder: (context, ref, _) {
        c = ProviderScope.containerOf(context);
        return const SizedBox();
      }))),
    ));
    c.read(backgroundControllerProvider).inFront = () => true;
    await c.read(queueProvider.notifier).refresh();
    await settle(tester);
    expect(c.read(queueProvider).jobs.single.job.needsChoice, isTrue);
    expect(notes.shown, isEmpty);
    expect(notes.bounces, 0);
  });

  testWidgets('Library: a re-dub of fixes keeps Watch & review, says "Re-dubbing", how many fixes and what waits',
      (tester) async {
    final api = FakeEngineApi([
      jobJson('j_r', 'preparing', running: true, file: '/v/Digimon S01E01.mkv', eta: {'percent': 4, 'eta_s': 600, 'stage': 'preparing'})
        ..['redub_fixes'] = 6
        ..['fixes_waiting'] = 2
        ..['fixes_queued'] = true,
      jobJson('j_new', 'preparing', running: true, file: '/v/Haikyuu 01.mkv'),
    ]);
    api.reviewSaved['j_r'] = {
      'fixes': {'1': {'skip': true}, '2': {'skip': true}}, // added while it runs
    };
    await pumpQueue(tester, api: api);
    final card = find.byKey(const Key('job-j_r'));
    expect(find.descendant(of: card, matching: find.text('Re-dubbing')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.textContaining('Re-dubbing 6 fixes · 2 more waiting')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.textContaining('Preparing the script')), findsNothing);
    expect(find.byKey(const Key('review-j_r')), findsOneWidget);
    expect(find.byKey(const Key('pause-j_r')), findsOneWidget);
    expect(find.byKey(const Key('cancel-j_r')), findsOneWidget);
    expect(find.byKey(const Key('fixes-waiting-j_r')), findsNothing);
    // a new dub stays as it was
    final other = find.byKey(const Key('job-j_new'));
    expect(find.descendant(of: other, matching: find.textContaining('Preparing the script')), findsOneWidget);
    expect(find.byKey(const Key('review-j_new')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Fixes tab while a re-dub runs: each fix by its own name + "Re-dubbing…", locked; more fixes queue',
      (tester) async {
    final api = demoApi();
    api.jobs['j_done']!
      ..['state'] = 'dubbing'
      ..['running'] = true
      ..['redub_fixes'] = 1
      ..['eta'] = {'percent': 30, 'eta_s': 300, 'stage': 'dubbing'};
    api.lineJson[2]['pending'] = true; // line 3 is in the running re-dub
    api.reviewSaved['j_done'] = {
      'running': {
        'fixes': {'3': {'new_take': true, 'more_room': true, 'suggested': 'Re-dub with more time'}},
        'names': <String, Object?>{},
        'line_ids': [3],
      },
    };
    await pump(tester, api);
    expect(find.textContaining('Re-dubbing 1 fix'), findsOneWidget); // the progress banner, not "Preparing the script"
    await tab(tester, 'fixes');
    final row = find.byKey(const Key('fixrow-run-3'));
    expect(row, findsOneWidget);
    expect(find.descendant(of: row, matching: find.textContaining('Re-dub with more time  Re-dubbing…')), findsOneWidget);
    expect(find.textContaining('saved fix, not re-dubbed yet'), findsNothing);
    expect(find.byKey(const Key('fixrow-remove-3')), findsNothing);
    expect(find.byKey(const Key('apply-bar')), findsNothing); // nothing new waits

    // line 3 is locked; another line can still be fixed and queued
    await tab(tester, 'lines');
    await tester.tap(find.byKey(const Key('jump-3')));
    await settle(tester);
    expect(find.byKey(const Key('locked-3')), findsOneWidget);
    expect(find.byKey(const Key('fix-3')), findsNothing);
    final c = ProviderScope.containerOf(tester.element(find.byKey(const Key('locked-3'))));
    final ctl = c.read(reviewProvider('j_done').notifier);
    ctl.addFixes({3: const LineFix(skip: true), 4: const LineFix(skip: true)});
    await settle(tester);
    expect(c.read(reviewProvider('j_done')).value!.fixes.keys, [4]); // the locked line kept as it is
    await tab(tester, 'fixes');
    expect(find.text('Apply when this finishes'), findsOneWidget);
    await tester.tap(find.byKey(const Key('apply')));
    await settle(tester);
    expect(api.calls, contains('redub-after j_done'));
    expect(api.redubs.last, [4]);
    expect(find.textContaining('start by themselves when the re-dub running now finishes'), findsOneWidget);
    expect(find.byKey(const Key('fixrow-4')), findsOneWidget); // still editable until it starts
    expect(tester.takeException(), isNull);
  });
}

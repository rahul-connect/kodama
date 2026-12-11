import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/app/window.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle, text;
import 'quick_fix_test.dart' show dragOver, tapAt, tapKey;
import 'review_helpers.dart';
import 'review_screen_test.dart' show pumpReview;

String fieldText(WidgetTester tester, String key) =>
    tester.widget<MacosTextField>(find.byKey(Key(key))).controller!.text;

void main() {
  testWidgets('AI flags: none in the list; Fix this line says the problems in one line and offers the suggested fix', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    expect(find.textContaining('Possible problem'), findsNothing);
    expect(find.byKey(const Key('problem-3')), findsOneWidget); // one small neutral circle, no words
    expect(find.text('Refine'), findsNothing); // the fix flow is called Fix
    expect(find.text('Fix…'), findsNothing);

    // line 2: the checks it still fails, in ONE short line; the engine's suggested fix as one button
    await tapKey(tester, 'fix-2');
    expect(text(tester, 'problems-2'),
        "Possible problems: unclear words (heard 'Four times, Erky.') · starts or ends at the wrong moment");
    expect(find.textContaining('The AI thinks'), findsNothing);
    expect(find.text('Re-dub with more time'), findsOneWidget);
    // the chips stay; only the one matching the suggested fix is preselected
    expect(tester.widget<AppButton>(find.byKey(const Key('fixmenu-2-cut_off'))).secondary, isFalse);
    for (final k in ['wrong_words', 'wrong_voice', 'too_fast', 'wrong_emotion']) {
      expect(tester.widget<AppButton>(find.byKey(Key('fixmenu-2-$k'))).secondary, isTrue, reason: k);
    }
    await tapKey(tester, 'fixmenu-2-wrong_words');
    expect(find.text('Fix · Wrong words · line 2'), findsOneWidget);
    await tapKey(tester, 'quick-cancel');

    // the suggested fix goes to Fixes as it is (new take + more time), nothing runs
    await tapKey(tester, 'fix-2');
    await tapKey(tester, 'suggested-2');
    expect(find.byKey(const Key('fixmenu-2')), findsNothing);
    await tab(tester, 'fixes');
    expect(find.text('Cut off → more time, new take'), findsOneWidget);
    expect(api.redubs, isEmpty);
    await tab(tester, 'lines');

    // line 1: only a minor hint → no problem line, no suggested fix, nothing preselected
    await tapKey(tester, 'fix-1');
    expect(find.byKey(const Key('problems-1')), findsNothing);
    expect(find.byKey(const Key('suggested-1')), findsNothing);
    for (final k in ['wrong_voice', 'wrong_words', 'too_fast', 'cut_off', 'wrong_emotion']) {
      expect(tester.widget<AppButton>(find.byKey(Key('fixmenu-1-$k'))).secondary, isTrue, reason: k);
    }
  });

  testWidgets('Settings: "Show AI quality hints in the list" is off by default and remembered', (tester) async {
    final scope = await fakeScope(api: FakeEngineApi([]));
    await tester.binding.setSurfaceSize(const Size(1100, 3200));
    await tester.pumpWidget(ProviderScope(
      retry: (_, _) => null,
      overrides: scope,
      child: const MacosApp(home: SettingsView(), debugShowCheckedModeBanner: false),
    ));
    await settle(tester);
    expect(find.text('Show AI quality hints in the list'), findsOneWidget);
    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool('show_ai_hints'), isNull); // off
    await tester.tap(find.byKey(const Key('show-ai-hints')));
    await settle(tester);
    expect(sp.getBool('show_ai_hints'), isTrue);
  });

  testWidgets('a quiet optional filter: lines the AI suggests checking, off by default', (tester) async {
    await pumpReview(tester, demoApi());
    expect(find.byKey(const Key('line-1')), findsOneWidget);
    await pickMenu(tester, 'line-filter', 'ai');
    expect(find.textContaining('AI suggests checking'), findsWidgets); // the filter's label
    expect(find.byKey(const Key('line-1')), findsNothing);
    expect(find.byKey(const Key('line-2')), findsOneWidget);
    expect(find.byKey(const Key('line-3')), findsOneWidget);
  });

  testWidgets('a possible problem: a small neutral circle (always shown) that opens Fix', (tester) async {
    await pumpReview(tester, demoApi());
    expect(find.byKey(const Key('problem-3')), findsOneWidget);
    expect(find.byKey(const Key('problem-2')), findsNothing); // re-dubbed earlier: the orange Fixed marker instead
    expect(find.byKey(const Key('fixed-2')), findsOneWidget);
    expect(find.byKey(const Key('problem-1')), findsNothing); // a minor hint is not a problem
    expect(find.textContaining('Possible problem'), findsNothing);
    await tapKey(tester, 'problem-3');
    expect(find.byKey(const Key('fixmenu-3')), findsOneWidget);
    expect(find.byKey(const Key('problems-3')), findsOneWidget);
  });

  testWidgets('Fix… menu: every quick fix, the editor, and Ask Kodama prefilled with the line\'s time', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await tapKey(tester, 'fix-3');
    for (final k in ['wrong_voice', 'wrong_words', 'too_fast', 'cut_off', 'wrong_emotion', 'keep_original', 'edit', 'ask']) {
      expect(find.byKey(Key('fixmenu-3-$k')), findsOneWidget, reason: k);
    }
    await tapKey(tester, 'fixmenu-3-wrong_emotion');
    expect(find.byKey(const Key('qemotion')), findsOneWidget);
    await tapKey(tester, 'quick-cancel');

    await tapKey(tester, 'fix-3');
    await tapKey(tester, 'fixmenu-3-ask');
    expect(fieldText(tester, 'ask-field'), 'From 0:13 to 0:16 (line 3): '); // line 3: 12.0-14.5 + 1.2 s offset
    await tester.enterText(find.byKey(const Key('ask-field')), '${fieldText(tester, 'ask-field')}Ippo sounds bored');
    await tapKey(tester, 'ask-go');
    expect(api.asked.single['text'], 'From 0:13 to 0:16 (line 3): Ippo sounds bored');
    expect(api.asked.single['range'], [13.2, 15.7]);
  });

  testWidgets('timeline: Ask Kodama from a drag or a click, prefilled with the time range', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await dragOver(tester, 3.0, 7.0);
    await tapKey(tester, 'quick-ask');
    expect(find.byKey(const Key('quick-menu')), findsNothing);
    expect(fieldText(tester, 'ask-field'), 'From 0:03 to 0:07 (lines 1–2): ');
    expect(find.byKey(const Key('ask-range')), findsOneWidget);

    await tapAt(tester, 30.0); // no line there: asking still works
    await tapKey(tester, 'quick-ask');
    expect(fieldText(tester, 'ask-field'), 'From 0:30 to 0:30: ');
  });

  testWidgets('speakers not identified / no good voice reference: a clear warning above the lines', (tester) async {
    final ok = demoApi();
    await pumpReview(tester, ok);
    expect(find.byKey(const Key('speaker-notice')), findsNothing);

    final api = demoApi()
      ..speakersJson = {
        'source': 'language model',
        'model': 'groq/openai/gpt-oss-120b',
        'warning': {
          'message': 'Speakers could not be identified for 10 of 40 lines (guessed by groq/openai/gpt-oss-120b).',
          'action': 'Set the right character on those lines (Fix → Wrong voice).',
        },
      }
      ..voicesJson = [
        {'character': 'Kamogawa', 'lines': 9, 'reference': {'lines': [3, 12], 'seconds': 7.4, 'snr_db': 19.2}, 'warning': null},
        {'character': 'Aoki', 'lines': 2, 'reference': null,
         'warning': 'no good voice reference: only 1.6 s of speech; its lines keep their own clip as the voice'},
      ];
    await pumpReview(tester, api);
    expect(text(tester, 'speaker-warning'), startsWith('⚠ Speakers could not be identified for 10 of 40 lines'));
    expect(find.textContaining('Set the right character'), findsOneWidget);
    expect(text(tester, 'voice-warning-Aoki'), startsWith('⚠ Aoki: no good voice reference'));
    expect(find.byKey(const Key('voice-warning-Kamogawa')), findsNothing);
  });

  testWidgets('warnings, flags and the Fix… menu fit the minimum window size', (tester) async {
    final size = Size(AppWindow.minSize.width - 200, AppWindow.minSize.height - 52);
    final api = demoApi()
      ..speakersJson = {
        'source': 'none',
        'warning': {'message': 'Speakers could not be identified: no language model answered.', 'action': 'Add a Gemini key.'},
      };
    await pumpReview(tester, api, size: size);
    expect(find.byKey(const Key('speaker-warning')), findsOneWidget);
    await tapKey(tester, 'fix-2');
    await tester.ensureVisible(find.byKey(const Key('fixmenu-2-ask')));
    await tapKey(tester, 'fixmenu-2-ask');
    expect(find.byKey(const Key('ask-kodama')), findsOneWidget);
  });

  group('clip length: the second field is an end time (with a colon) or seconds', () {
    for (final (second, want) in [('3:45', 120.0), ('03:45', 120.0), ('120', 120.0), ('90 s', 90.0)]) {
      testWidgets('1:45 + "$second" → $want s', (tester) async {
        final api = FakeEngineApi([]);
        await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/Ippo.mkv']));
        await tester.tap(find.byKey(const Key('add-videos')));
        await settle(tester);
        await tester.tap(find.byKey(const Key('only-clip')));
        await settle(tester);
        expect(find.text('end 3:45 or 120 s'), findsOneWidget); // the hint
        await tester.enterText(find.byKey(const Key('clip-start')), '1:45');
        await tester.enterText(find.byKey(const Key('clip-duration')), second);
        await tester.tap(find.byKey(const Key('dub')));
        await settle(tester);
        expect(api.lastCreate!['options'], containsPair('start', '1:45'));
        expect(api.lastCreate!['options'], containsPair('duration', want));
      });
    }

    testWidgets('an end before the start is refused with a hint', (tester) async {
      final api = FakeEngineApi([]);
      await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/Ippo.mkv']));
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('only-clip')));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('clip-start')), '3:45');
      await tester.enterText(find.byKey(const Key('clip-duration')), '1:45');
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate, isNull);
      expect(find.textContaining('an end time (e.g. 3:45) or a length in seconds'), findsOneWidget);
    });
  });

  testWidgets('waiting for the GPU: no percent that reads like dubbing progress', (tester) async {
    final api = FakeEngineApi([
      jobJson('j_w', 'waiting_gpu', running: true, eta: {'percent': 48, 'eta_s': 400, 'stage': 'waiting_gpu'}),
      jobJson('j_d', 'dubbing', running: true, eta: {'percent': 60, 'eta_s': 300, 'stage': 'dubbing'}),
    ]);
    await pumpQueue(tester, api: api);
    final w = text(tester, 'details-j_w');
    expect(w, contains('Waiting for the GPU'));
    expect(w, isNot(contains('%')));
    expect(w, contains('about 7 min left'));
    expect(find.byKey(const Key('bar-j_w')), findsNothing);
    expect(find.text('Waiting'), findsOneWidget); // the badge does not say "Dubbing" either
    expect(text(tester, 'details-j_d'), contains('60 %'));
  });
}

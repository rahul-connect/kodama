import 'package:aidub_studio/app/window.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show pumpQueue, settle, text;
import 'quick_fix_test.dart' show dragOver, tapAt, tapKey;
import 'review_screen_test.dart' show pumpReview;

String fieldText(WidgetTester tester, String key) =>
    tester.widget<MacosTextField>(find.byKey(Key(key))).controller!.text;

void main() {
  testWidgets('a flag is a small warning; clicking it opens the matching fix', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    expect(find.byType(PushButton).evaluate().where((e) => (e.widget.key as ValueKey?)?.value == 'flag-2-wrong_words'), isEmpty);
    expect(find.text('⚠ Possible problem: words not clear'), findsOneWidget);
    expect(find.text('Heard: "Four times, Erky."'), findsOneWidget);

    // words not clear → Wrong words, with the line's text to correct
    await tapKey(tester, 'flag-2-wrong_words');
    expect(find.text('Wrong words · line 2'), findsOneWidget);
    expect(fieldText(tester, 'qtext-2'), 'F-F-Four times, Aoki.');
    await tapKey(tester, 'quick-cancel');

    // doesn't sound like the character → Wrong voice (who it sounds like)
    await tapKey(tester, 'flag-2-weak_voice_match');
    expect(find.text('Wrong voice · line 2'), findsOneWidget);
    expect(find.byKey(const Key('voice-Aoki')), findsOneWidget);
    await tapKey(tester, 'quick-cancel');

    // timing off: the Fix… menu opens with "Cut off" chosen, nothing is added yet
    await tapKey(tester, 'flag-2-timing');
    expect(find.byKey(const Key('fixmenu-2')), findsOneWidget);
    expect(tester.widget<PushButton>(find.byKey(const Key('fixmenu-2-cut_off'))).secondary, isFalse);
    expect(tester.widget<PushButton>(find.byKey(const Key('fixmenu-2-wrong_words'))).secondary, isTrue);
    expect(find.byKey(const Key('pending-2')), findsNothing);
    await tapKey(tester, 'fixmenu-2-cut_off');
    expect(text(tester, 'take-2'), 'Fix: new take, more room');
  });

  testWidgets('Fix… menu: every quick fix, the editor, and Describe prefilled with the line\'s time', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await tapKey(tester, 'fix-3');
    for (final k in ['wrong_voice', 'wrong_words', 'too_fast', 'cut_off', 'wrong_emotion', 'keep_original', 'edit', 'describe']) {
      expect(find.byKey(Key('fixmenu-3-$k')), findsOneWidget, reason: k);
    }
    await tapKey(tester, 'fixmenu-3-wrong_emotion');
    expect(find.byKey(const Key('qemotion')), findsOneWidget);
    await tapKey(tester, 'quick-cancel');

    await tapKey(tester, 'fix-3');
    await tapKey(tester, 'fixmenu-3-describe');
    expect(fieldText(tester, 'describe'), 'From 0:13 to 0:16 (line 3): '); // line 3: 12.0-14.5 + 1.2 s offset
    await tester.enterText(find.byKey(const Key('describe')), '${fieldText(tester, 'describe')}Ippo sounds bored');
    await tapKey(tester, 'describe-go');
    expect(api.quick.single, startsWith('describe From 0:13 to 0:16 (line 3): Ippo sounds bored'));
  });

  testWidgets('timeline: Describe the problem from a drag or a click, prefilled with the time range', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await dragOver(tester, 3.0, 7.0);
    await tapKey(tester, 'quick-describe');
    expect(find.byKey(const Key('quick-menu')), findsNothing);
    expect(fieldText(tester, 'describe'), 'From 0:03 to 0:07 (lines 1–2): ');
    await tapKey(tester, 'describe-close');

    await tapAt(tester, 30.0); // no line there: describing still works
    await tapKey(tester, 'quick-describe');
    expect(fieldText(tester, 'describe'), 'At 0:30: ');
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
    expect(find.textContaining('What to do: Set the right character'), findsOneWidget);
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
    await tester.ensureVisible(find.byKey(const Key('fixmenu-2-describe')));
    await tapKey(tester, 'fixmenu-2-describe');
    expect(find.byKey(const Key('describe-box')), findsOneWidget);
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

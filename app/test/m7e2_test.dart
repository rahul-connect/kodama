import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;

import 'fakes.dart';
import 'quick_fix_test.dart' show tapKey;
import 'queue_screen_test.dart' show settle, text;
import 'review_helpers.dart' show tab;
import 'review_screen_test.dart' show clips;
import 'watch_review_test.dart' show pump;

/// M7e part 2 at 1000×680: Ask Kodama (a proposal first, Add → Fixes, Apply; refusals; the cap note; the best-model
/// choice) and character voices (other voices with samples, the chosen one for the series + the re-dub offer,
/// "Keep this voice" and the locked state in Fix → Wrong voice).
void main() {
  Future<void> show(WidgetTester tester, String key) async {
    final f = find.byKey(Key(key));
    if (f.evaluate().isEmpty) {
      await tester.scrollUntilVisible(f, 80,
          scrollable: find.descendant(of: find.byKey(const Key('ask-kodama')), matching: find.byType(Scrollable)).first);
    }
    await tester.ensureVisible(f);
    await settle(tester);
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await show(tester, key);
    await tester.tap(find.byKey(Key(key)));
    await tester.pump(const Duration(milliseconds: 300));
    await settle(tester);
  }

  Future<void> ask(WidgetTester tester, String text) async {
    await tab(tester, 'ask');
    await tester.enterText(find.byKey(const Key('ask-field')), text);
    await tap(tester, 'ask-go');
  }

  final whole = <String, dynamic>{
    'reply': "Here's what I'd change in the episode.",
    'proposal': [
      {'id': 0, 'type': 'lines', 'lines': [2], 'change': {'new_take': true, 'stronger_emotion': true, 'emotion': 'fierce'},
       'label': 'Re-do 1 line of Ippo (0:08-0:12), sounding fierce'},
      {'id': 1, 'type': 'name', 'name': 'Aoki', 'say': 'Ah-oh-kee', 'lines': [4], 'label': 'Say "Aoki" as "Ah-oh-kee" (whole series)'},
      {'id': 2, 'type': 'style', 'style': {'honorifics': 'keep', 'register': 'casual', 'language': 'mild'},
       'series': 'Hajime no Ippo', 'lines': [1, 3], 'label': 'Translation style: keep honorifics (whole series; 2 lines here)'},
      {'id': 3, 'type': 'voice', 'character': 'Ippo', 'lines': [2], 'label': 'Choose another voice for Ippo (whole series; 1 lines here)'},
    ],
    'estimate': {'lines': 4, 'total_s': 540, 'setup_s': 350, 'summary': 'about 9 min on the GPU'},
    'note': '',
    'refused': null,
    'provider': 'gemini-3.8-flash',
    'calls': 2,
  };

  testWidgets('Ask Kodama: a proposal with the GPU time; Add → Fixes; nothing runs until Apply', (tester) async {
    final api = demoApi()..askJson = [whole];
    await pump(tester, api); // 1000×680
    expect(find.byKey(const Key('ask-placeholder')), findsNothing);
    await ask(tester, "Takamura sounds too calm, Aoki is said wrong, keep the -san, I don't like Ippo's voice");
    expect(api.asked.single['range'], isNull); // the whole video
    expect(text(tester, 'ask-reply'), "Here's what I'd change in the episode.");
    await show(tester, 'ask-estimate');
    expect(text(tester, 'ask-estimate'), 'Re-dub: about 9 min on the GPU');
    expect(find.byKey(const Key('ask-voice-3')), findsOneWidget); // a voice is a choice, not a tick
    await show(tester, 'ask-add');
    expect(find.text('Add 3 fixes'), findsOneWidget);
    expect(api.patches, isEmpty);
    expect(api.calls.where((c) => c.startsWith('style')), isEmpty);

    await tap(tester, 'ask-add');
    expect(find.byKey(const Key('ask-added')), findsOneWidget);
    expect(find.text('Fixes (3)'), findsOneWidget); // the line, the name, the style
    await tab(tester, 'fixes');
    expect(find.byKey(const Key('fixrow-style')), findsOneWidget);
    expect(find.byKey(const Key('fixrow-name-Aoki')), findsOneWidget);
    expect(api.redubs, isEmpty);
    await tapKey(tester, 'apply');
    expect(api.calls, contains('style s_hajime-no-ippo keep casual mild')); // saved only now
    expect(api.redubs.single, [1, 2, 3]); // the fixed line + the style's lines (+ the name's lines from /names)
  });

  testWidgets('Ask Kodama: a polite refusal with the closest thing it can do; a note when a request was too big',
      (tester) async {
    final api = demoApi()
      ..askJson = [
        {'reply': '', 'proposal': [], 'refused': {'message': "I can't add scenes to the video.",
                                                   'suggestion': 'I can redo the lines of a stretch.'}},
        {'reply': 'I looked at the first part.', 'proposal': [], 'note': 'That was a big request: Kodama stopped after 3 steps.'},
      ];
    await pump(tester, api);
    await ask(tester, 'add a training montage');
    expect(find.byKey(const Key('ask-refused')), findsOneWidget);
    expect(text(tester, 'ask-suggestion'), 'What Kodama can do: I can redo the lines of a stretch.');
    expect(find.byKey(const Key('ask-add')), findsNothing);
    await ask(tester, 'check every line one by one');
    expect(text(tester, 'ask-note'), 'That was a big request: Kodama stopped after 3 steps.');
  });

  testWidgets('Ask Kodama: the best model is busy → ask the next one (only when the user says so)', (tester) async {
    final api = demoApi()
      ..askJson = [
        {'proposal': [], 'best_unavailable': {'best': 'gemini-3.8-flash', 'next': {'provider': 'groq', 'label': 'groq/gpt-oss-120b', 'grade': 'good'}}},
        whole,
      ];
    await pump(tester, api);
    await ask(tester, 'keep line 3');
    expect(find.byKey(const Key('ask-best-busy')), findsOneWidget);
    expect(find.text('Ask GPT-OSS 120B on Groq (Good)'), findsOneWidget);
    await tap(tester, 'ask-allow-lower');
    expect(api.asked.map((a) => a['allow_lower']), [false, true]);
    expect(find.byKey(const Key('ask-item-0')), findsOneWidget);
  });

  testWidgets('a seek-bar range prefills Ask Kodama and is sent along', (tester) async {
    final api = demoApi()..askJson = [whole];
    await pump(tester, api);
    await tapKey(tester, 'fix-3');
    await tapKey(tester, 'fixmenu-3-ask');
    expect(find.byKey(const Key('ask-range')), findsOneWidget);
    await tap(tester, 'ask-go');
    expect(api.asked.single['range'], [13.2, 15.7]);
    // "Ask about the whole episode"
    await tap(tester, 'ask-range-clear');
    expect(find.byKey(const Key('ask-range')), findsNothing);
  });

  testWidgets("I don't like this voice: other voices with samples, the chosen one for the series, re-dub offered",
      (tester) async {
    final api = voicesApi(demoApi()..askJson = [whole]);
    api.alternativesJson['Ippo'] = [
      {'id': 'alt1', 'clips': ['c_i3'], 'seconds': 5.2, 'episode': 'Hajime_no_Ippo_New_Challenger_24', 'text': 'Okay.'},
      {'id': 'alt2', 'clips': ['c_i4', 'c_i5'], 'seconds': 6.1, 'episode': 'Hajime_no_Ippo_Rising_02', 'text': 'Here I go!'},
    ];
    await pump(tester, api);
    await ask(tester, "I don't like Ippo's voice");
    await tap(tester, 'ask-voice-3');
    expect(find.byKey(const Key('voice-choice')), findsOneWidget);
    expect(find.byKey(const Key('alt-alt1')), findsOneWidget);
    expect(find.byKey(const Key('alt-alt2')), findsOneWidget);
    expect(text(tester, 'voice-lock-state'), 'The current voice was picked automatically.');
    await tester.tap(find.byKey(const Key('alt-play-alt2')));
    await settle(tester);
    expect(api.played.last, 'sample Ippo c_i4,c_i5');
    expect(clips.played, isNotEmpty);

    await tester.tap(find.byKey(const Key('alt-use-alt2')));
    await settle(tester);
    expect(api.voicePatches.last, {'reference': {'character': 'Ippo', 'clips': ['c_i4', 'c_i5']}});
    expect(text(tester, 'voice-redub-text'), startsWith("Re-dub Ippo's 1 line in this episode with it?"));
    expect(api.redubs, isEmpty);
    await tester.tap(find.byKey(const Key('voice-redub')));
    await settle(tester);
    expect(find.byKey(const Key('voice-choice')), findsNothing);
    expect(find.text('Fixes (1)'), findsOneWidget); // a pending fix, nothing runs yet
    expect(api.redubs, isEmpty);
  });

  testWidgets('Fix → Wrong voice: "Keep this voice" locks it for the series, the locked state is visible', (tester) async {
    final api = voicesApi(demoApi());
    await pump(tester, api);
    await tapKey(tester, 'fix-2');
    await tapKey(tester, 'fixmenu-2-wrong_voice');
    final tools = find.byKey(const Key('voice-tools-open'));
    if (tools.evaluate().isNotEmpty) {
      await tester.ensureVisible(tools); // below the character buttons (New character…, Rename…)
      await tester.pump();
      await tester.tap(tools);
      await settle(tester);
    }
    await tester.ensureVisible(find.byKey(const Key('lock-Ippo')));
    expect(find.byKey(const Key('voice-locked-Ippo')), findsNothing);
    await tester.tap(find.byKey(const Key('lock-Ippo')));
    await settle(tester);
    expect(api.voicePatches.last, {'lock': {'character': 'Ippo', 'locked': true}});
    expect(find.byKey(const Key('voice-locked-Ippo')), findsOneWidget);
    expect(find.text('Choose automatically'), findsOneWidget);
    expect(find.byKey(const Key('dislike-Ippo')), findsOneWidget);
  });
}

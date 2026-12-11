import 'package:aidub_studio/app/window.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show settle, text;
import 'review_helpers.dart';
import 'review_screen_test.dart' show clips, pumpReview;

/// The point on the seek bar at video time [s] (the demo video is 81.19 s long).
Offset lane(WidgetTester tester, double s) {
  final r = tester.getRect(find.byKey(const Key('lane')));
  return Offset(r.left + r.width * s / 81.19, r.center.dy);
}

/// Pick the moment [s] on the seek bar for a fix: a short drag around it (a plain click only seeks).
Future<void> tapAt(WidgetTester tester, double s) => dragOver(tester, s - 0.3, s + 0.3);

Future<void> dragOver(WidgetTester tester, double from, double to) async {
  final g = await tester.startGesture(lane(tester, from), kind: PointerDeviceKind.mouse);
  for (var i = 1; i <= 5; i++) {
    await g.moveTo(Offset.lerp(lane(tester, from), lane(tester, to), i / 5)!);
    await tester.pump();
  }
  await g.up();
  await settle(tester);
}

Future<void> tapKey(WidgetTester tester, String key) async {
  if (find.byKey(Key(key)).evaluate().isEmpty) {
    // a line's buttons are in its expanded row; Apply / Undo / Discard in the Fixes tab
    if (RegExp(r'^(fix|play-orig|play-dub|versions|mark)-(\d+)$').firstMatch(key) case final m?) {
      await openLine(tester, int.parse(m[2]!));
    } else if (const ['apply', 'undo', 'discard'].contains(key)) {
      await tab(tester, 'fixes');
    }
  }
  await tester.ensureVisible(find.byKey(Key(key)));
  await tester.pump();
  await tester.tap(find.byKey(Key(key)));
  await tester.pump(const Duration(milliseconds: 300)); // the estimate is debounced
  await settle(tester);
}

void main() {
  testWidgets('click a moment: the menu for that line; Keep original is a fix at once, Undo takes it back', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await tapAt(tester, 14.0); // line 3 plays at 13.2-15.7 (line time + 1.2 s offset)
    expect(text(tester, 'quick-what'), 'Line 3:');
    await tapKey(tester, 'quick-keep_original');
    expect(find.byKey(const Key('quick-menu')), findsNothing);
    expect(find.byKey(const Key('pending-3')), findsOneWidget);
    expect(find.text('(the original voice is kept)'), findsOneWidget);
    await tapKey(tester, 'undo');
    expect(find.byKey(const Key('pending-3')), findsNothing);

    // a moment between lines takes the nearest line within a second; far from any line: nothing to fix
    await tapAt(tester, 30.0);
    expect(text(tester, 'quick-what'), 'No dubbed line here:');
    expect(find.byKey(const Key('quick-wrong_voice')), findsNothing);
    await tapKey(tester, 'quick-close');
    expect(find.byKey(const Key('quick-menu')), findsNothing);
  });

  testWidgets('drag a range: every line it touches; Wrong voice suggests the top audio matches', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await dragOver(tester, 3.0, 7.0); // lines 1 (2.05-5.47) and 2 (6.3-7.6)
    expect(text(tester, 'quick-what'), 'Lines 1–2 (2):');
    await tapKey(tester, 'quick-wrong_voice');
    expect(api.quick, ['voices 1']);
    expect(find.byKey(const Key('voice-Aoki')), findsOneWidget); // best match first
    expect(find.text('Aoki  74 %'), findsOneWidget);
    await tapKey(tester, 'voice-Aoki');
    expect(text(tester, 'char-1'), 'Aoki');
    expect(text(tester, 'char-2'), 'Aoki');
    expect(await pendingCount(tester), '2 fixes waiting · 2 lines to re-dub');
  });

  testWidgets('Wrong voice opens the character\'s saved voice (no separate Voices screen)', (tester) async {
    final api = voicesApi(demoApi());
    await pumpReview(tester, api);
    await tapAt(tester, 14.0);
    await tapKey(tester, 'quick-wrong_voice');
    await tapKey(tester, 'voice-tools-open');
    expect(find.byKey(const Key('voice-tools')), findsOneWidget);
  });

  testWidgets('wrong words (re-adapt), too fast (shorter), cut off, wrong emotion → one Apply', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);

    // wrong words: prefilled with the dub, "Re-adapt from subtitle" asks the engine
    await tapAt(tester, 7.0);
    await tapKey(tester, 'quick-wrong_words');
    expect(tester.widget<MacosTextField>(find.byKey(const Key('qtext-2'))).controller!.text, 'F-F-Four times, Aoki.');
    await tapKey(tester, 'readapt-2');
    expect(api.quick, ['adapt 2 subtitle']);
    await tapKey(tester, 'quick-save');
    expect(text(tester, 'dub-2'), 'Readapted 2.');

    // too fast: a shorter line is proposed at once
    await tapAt(tester, 2.5);
    await tapKey(tester, 'quick-too_fast');
    expect(api.quick.last, 'adapt 1 shorter');
    await tapKey(tester, 'quick-save');
    expect(text(tester, 'dub-1'), 'Short 1.');

    // cut off: more room + a new take, no questions
    await tapAt(tester, 14.0);
    await tapKey(tester, 'quick-cut_off');
    await openLine(tester, 3);
    expect(text(tester, 'take-3'), 'Fix: new take, more room');

    // wrong emotion: a stronger reference, the wanted emotion, another clip of the same character
    await tapAt(tester, 52.0);
    await tapKey(tester, 'quick-wrong_emotion');
    await tester.enterText(find.byKey(const Key('qemotion')), 'excited');
    await tapKey(tester, 'quick-save');
    await openLine(tester, 4);
    expect(text(tester, 'take-4'), 'Fix: sound excited, new take, stronger emotion');

    await tapKey(tester, 'apply');
    expect(api.patches.single, [
      {'id': 1, 'dub_text': 'Short 1.'},
      {'id': 2, 'dub_text': 'Readapted 2.'},
      {'id': 3, 'new_take': true, 'more_room': true},
      {'id': 4, 'emotion': 'excited', 'new_take': true, 'stronger_emotion': true},
    ]);
    expect(api.redubs.single, [1, 2, 3, 4]);
  });

  testWidgets('Ask Kodama: proposals are confirmed first, only the ticked ones are added', (tester) async {
    final api = demoApi()..askJson = [askAnswer];
    await pumpReview(tester, api);
    await tapKey(tester, 'ask-open');
    await tester.enterText(find.byKey(const Key('ask-field')), 'Ippo sounds bored, keep line 3, Aoki is said wrong');
    await tapKey(tester, 'ask-go');
    expect(api.asked.single['text'], startsWith('Ippo sounds bored'));
    expect(find.byKey(const Key('ask-item-0')), findsOneWidget);
    expect(find.byKey(const Key('ask-item-2')), findsOneWidget);
    expect(find.byKey(const Key('ask-note')), findsOneWidget);
    // nothing is a fix yet
    expect(find.byKey(const Key('pending-2')), findsNothing);
    expect(find.byKey(const Key('apply-bar')), findsNothing);

    await tapKey(tester, 'ask-item-1'); // untick "keep line 3"
    expect(find.text('Add 2 fixes'), findsOneWidget);
    await tapKey(tester, 'ask-add');
    expect(find.byKey(const Key('ask-added')), findsOneWidget);
    await tab(tester, 'lines');
    expect(find.byKey(const Key('pending-2')), findsOneWidget);
    expect(find.byKey(const Key('pending-3')), findsNothing);
    await openLine(tester, 2);
    expect(text(tester, 'take-2'), 'Fix: sound excited, new take, stronger emotion');
    expect(await pendingCount(tester), '2 fixes waiting · 1 line to re-dub');
    expect(api.patches, isEmpty); // applied only with "Apply fixes"
    await tapKey(tester, 'undo');
    expect(find.byKey(const Key('pending-2')), findsNothing);
  });

  testWidgets('earlier versions: listen to the old voice, revert makes it a pending fix', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    expect(find.byKey(const Key('versions-1')), findsNothing);
    await tapKey(tester, 'versions-2');
    expect(find.textContaining('Before (v1): "F-F-Four times."'), findsOneWidget);
    clips.played.clear();
    await tapKey(tester, 'vplay-2-1');
    expect(api.quick.last, 'audio 2 v1');
    expect(clips.played, [4]);
    await tapKey(tester, 'revert-2-1');
    expect(api.quick.last, 'revert 2 v1');
    expect(text(tester, 'dub-2'), 'F-F-Four times.');
    expect(find.byKey(const Key('pending-2')), findsOneWidget);
    expect(await pendingCount(tester), '1 fix waiting · 1 line to re-dub');
  });

  testWidgets('quick fixes at the minimum window size (1000×680): menu, form and describe fit', (tester) async {
    final size = Size(AppWindow.minSize.width - 200, AppWindow.minSize.height - 52);
    await pumpReview(tester, demoApi()..askJson = [askAnswer], size: size);
    await dragOver(tester, 2.0, 16.0);
    expect(text(tester, 'quick-what'), 'Lines 1–3 (3):');
    await tapKey(tester, 'quick-wrong_words');
    expect(find.byKey(const Key('quick-form')), findsOneWidget);
    await tapKey(tester, 'ask-open');
    await tester.enterText(find.byKey(const Key('ask-field')), 'Ippo sounds bored');
    await tapKey(tester, 'ask-go');
    await tester.scrollUntilVisible(find.byKey(const Key('ask-add')), 80,
        scrollable: find.descendant(of: find.byKey(const Key('ask-kodama')), matching: find.byType(Scrollable)).first);
    expect(find.byKey(const Key('ask-add')), findsOneWidget);
    await tab(tester, 'lines');
    await tapKey(tester, 'quick-cancel');
    await tapAt(tester, 52.0);
    await tapKey(tester, 'quick-wrong_emotion');
    expect(find.byKey(const Key('qemotion')), findsOneWidget);
  });
}

/// What Ask Kodama proposes for "Ippo sounds bored, keep line 3, Aoki is said wrong".
const askAnswer = <String, dynamic>{
  'reply': 'Here is what I would change.',
  'proposal': [
    {'id': 0, 'type': 'lines', 'lines': [2], 'change': {'new_take': true, 'stronger_emotion': true, 'emotion': 'excited'},
     'label': 'Re-do 1 line of Ippo (0:07-0:12), sounding excited'},
    {'id': 1, 'type': 'lines', 'lines': [3], 'change': {'skip': true}, 'label': 'Keep the original voice for 1 line'},
    {'id': 2, 'type': 'name', 'name': 'Aoki', 'say': 'Ah-oh-kee', 'lines': [3], 'label': 'Say "Aoki" as "Ah-oh-kee" (whole series)'},
  ],
  'estimate': {'lines': 2, 'total_s': 300, 'setup_s': 120, 'summary': 'about 5 min'},
  'note': 'Only the lines you named.',
};

// Ask Kodama examples: the placeholder and 3 example chips are built from this job's own named characters and line
// times (no language model); a chip fills the box without sending; another set each time the tab opens.
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'package:kodama/core/api/models.dart';
import 'package:kodama/features/review/application/review_controller.dart';
import 'package:kodama/features/review/presentation/ask_kodama.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show settle;
import 'review_helpers.dart' show tab;
import 'watch_review_test.dart' show pump;

ReviewState state(List<Map<String, dynamic>> lines) =>
    ReviewState(media: null, lines: LinesInfo.fromJson({'dubbed': true, 'lines': lines}));

Map<String, dynamic> l(int id, double start, String? who) => {
      'id': id, 'start': start, 'end': start + 1, 'sub_text': 's', 'dub_text': 'd', 'character': who, 'skip': false,
      'flags': <String>[], 'warnings': <String>[],
    };

void main() {
  test('named speakers only, the most lines first; generic names skipped', () {
    final e = AskExamples.of(state([
      l(1, 10, 'Boy'), l(2, 20, 'Haru'), l(3, 26, 'Haru'), l(4, 30, 'Girls'), l(5, 40, 'Yujin'), l(6, 50, 'Haru'),
      l(7, 60, 'girl'), l(8, 70, null),
    ]));
    expect(e.placeholder, "e.g. Haru sounds too calm at 0:26, or Yujin's name is wrong in the whole episode");
    expect(e.all, [
      'Haru sounds too calm at 0:26',
      "Yujin's name is wrong in the whole episode",
      'Give Haru a younger voice',
      'Re-do everything after 0:50',
      'Keep the original voice when several people shout',
    ]);
    expect(e.all.join(' '), isNot(contains('Boy')));
  });

  test('no named characters: generic wording', () {
    final e = AskExamples.of(state([l(1, 10, 'Boy'), l(2, 26, 'boy'), l(3, 40, 'Girls'), l(4, 50, 'Boy')]));
    expect(e.placeholder, 'e.g. the boy sounds too calm at 0:26, or a name is wrong in the whole episode');
    expect(e.all.first, 'The boy sounds too calm at 0:26');
    expect(e.all[2], 'Give the boy a younger voice');
  });

  test('3 examples, a different set each time', () {
    final e = AskExamples.of(state([l(1, 10, 'Haru'), l(2, 20, 'Yujin')]));
    final rng = Random(1);
    var last = e.pick(rng);
    for (var i = 0; i < 20; i++) {
      final next = e.pick(rng);
      expect(next, hasLength(3));
      expect(next.toSet().length, 3);
      expect(next.join('|'), isNot(last.join('|')));
      last = next;
    }
  });

  testWidgets('the tab shows the job\'s names; a chip fills the box and sends nothing', (tester) async {
    final api = demoApi();
    await pump(tester, api);
    await tab(tester, 'ask');
    final field = tester.widget<MacosTextField>(find.byKey(const Key('ask-field')));
    // demo job: Kamogawa has the most lines, then Ippo; line times include the 1.2 s lead-in
    expect(field.placeholder, startsWith('e.g. Kamogawa sounds too calm at 0:'));
    expect(field.placeholder, contains("Ippo's name is wrong in the whole episode"));
    final chips = [for (var i = 0; i < 3; i++) find.byKey(Key('ask-example-$i'))];
    for (final c in chips) {
      expect(c, findsOneWidget);
    }
    expect(find.byKey(const Key('ask-example-3')), findsNothing);
    final first = tester.widget<Text>(find.descendant(of: chips.first, matching: find.byType(Text))).data!;
    await tester.tap(chips.first);
    await settle(tester);
    expect(field.controller!.text, first);
    expect(api.asked, isEmpty); // not sent

    // open the tab again: another set
    String set() => [
          for (var i = 0; i < 3; i++)
            tester.widget<Text>(find.descendant(of: find.byKey(Key('ask-example-$i')), matching: find.byType(Text))).data!
        ].join('|');
    final before = set();
    await tab(tester, 'lines');
    await tab(tester, 'ask');
    expect(set(), isNot(before));
  });
}

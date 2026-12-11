// Watch & review with the engine's dub-quality fields (docs/API.md "Dub quality"): the Fixed marker + filter, the
// Fixes tab items (what changes, play, edit, remove, jump) and the "shortened too much" offer for older dubs.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/features/review/presentation/review_panel.dart' show FixedIcon;

import 'fakes.dart';
import 'queue_screen_test.dart' show settle, text;
import 'quick_fix_test.dart' show tapKey;
import 'review_helpers.dart';
import 'review_screen_test.dart' show pumpReview;

Map<String, dynamic> shortened() => {
      'checked': 4,
      'requests': 1,
      'model': 'gemini-3.8-flash',
      'lines': [
        {'id': 3, 'sub_text': 'Now, choose one.', 'dub_text': 'Choose.', 'problems': ['shortened'], 'proposal': 'Now, choose one.'},
        {'id': 4, 'sub_text': 'Ryuhei Sawamura?', 'dub_text': 'Sawamura…?', 'problems': ['name_lost'],
         'proposal': 'Ryuhei Sawamura?'},
        {'id': 1, 'sub_text': 'x', 'dub_text': 'y', 'problems': ['shortened'], 'proposal': null},
      ],
    };

void main() {
  testWidgets('a re-dubbed line shows the grey Fixed marker; "Fixed" in the line filter', (tester) async {
    await pumpReview(tester, demoApi());
    expect(find.byKey(const Key('fixed-2')), findsOneWidget); // line 2 has an earlier version
    expect(find.byKey(const Key('fixed-1')), findsNothing);
    // line 2 still fails a check after its re-dub: the marker is orange and says so
    expect(
        find.byWidgetPredicate(
            (w) => w is MacosTooltip && w.message == 'Fixed · 1 earlier version · a possible problem remains'),
        findsOneWidget);
    expect(tester.widget<FixedIcon>(find.byKey(const Key('fixed-2'))).problem, isTrue);
    await pickMenu(tester, 'line-filter', 'fixed');
    expect(find.byKey(const Key('line-2')), findsOneWidget);
    expect(find.byKey(const Key('line-1')), findsNothing);
    expect(find.byKey(const Key('line-3')), findsNothing);
  });

  testWidgets('Fixes tab: what will change, play original / current dub, edit, remove; a click jumps there', (tester) async {
    final api = demoApi();
    final p = await pumpReview(tester, api);
    // a new text for line 4 and the suggested fix of line 3
    await openLine(tester, 4);
    await tapKey(tester, 'fix-4');
    await tapKey(tester, 'fixmenu-4-edit');
    await tester.enterText(find.byKey(const Key('edit-text')), 'See you later, Haru.');
    await tapKey(tester, 'edit-save');
    await openLine(tester, 3);
    await tapKey(tester, 'fix-3');
    await tapKey(tester, 'suggested-3');

    await tab(tester, 'fixes');
    expect(find.text('Wrong words → "See you later, Haru."'), findsOneWidget);
    expect(find.text('Cut off → more time, new take'), findsOneWidget);
    for (final k in ['orig', 'dub', 'edit', 'remove']) {
      expect(find.byKey(Key('fixrow-$k-4')), findsOneWidget, reason: k);
    }

    p.calls.clear();
    await tapKey(tester, 'fixrow-orig-4');
    expect(p.calls.first, 'audio 1'); // the original voice
    expect(p.calls, contains('play'));
    p.moveTo(const Duration(seconds: 55)); // past the line's end: back to the dub track
    await settle(tester);
    p.calls.clear();
    await tapKey(tester, 'fixrow-dub-4');
    expect(p.calls.first, 'audio 0'); // the current dub

    p.calls.clear();
    await tester.tap(find.text('Cut off → more time, new take'));
    await settle(tester);
    expect(p.calls.where((c) => c.startsWith('seek')), isNotEmpty); // jumped to line 3

    // ✕ removes only that fix (Undo brings it back); Apply still applies all the rest
    await tapKey(tester, 'fixrow-remove-3');
    expect(find.text('Cut off → more time, new take'), findsNothing);
    expect(text(tester, 'pending-count'), '1 fix waiting · 1 line to re-dub');

    // Edit: back in Lines with the line's editor open
    await tapKey(tester, 'fixrow-edit-4');
    expect(find.byKey(const Key('editor-4')), findsOneWidget);
    expect(find.byKey(const Key('edit-text')), findsOneWidget);

    await tab(tester, 'fixes');
    await tapKey(tester, 'apply');
    expect(api.patches.single, [
      {'id': 4, 'dub_text': 'See you later, Haru.'},
    ]);
    expect(api.redubs.single, [4]);
  });

  testWidgets('older dub: "n lines were shortened too much" once; Rewrite adds the proposals to Fixes', (tester) async {
    final api = demoApi()..clarityJson = shortened();
    await pumpReview(tester, api);
    expect(api.clarityCalls, 1);
    expect(text(tester, 'shortened-text'), '2 lines were shortened too much. Rewrite them?'); // only lines with a proposal
    await tapKey(tester, 'shortened-rewrite');
    expect(find.byKey(const Key('shortened-offer')), findsNothing);
    expect(api.redubs, isEmpty); // nothing runs until Apply fixes
    await tab(tester, 'fixes');
    expect(find.text('Wrong words → "Ryuhei Sawamura?"'), findsOneWidget);
    expect(find.text('Wrong words → "Now, choose one."'), findsNothing); // line 3 already says that: no change
    expect(api.reviewSaved['j_done']?['clarity_dismissed'], isTrue); // saved in the engine
  });

  testWidgets('Dismiss hides the offer for that job; it is not asked again', (tester) async {
    final api = demoApi()..clarityJson = shortened();
    await pumpReview(tester, api);
    await tapKey(tester, 'shortened-dismiss');
    expect(find.byKey(const Key('shortened-offer')), findsNothing);
    expect(api.patches, isEmpty);
    // the engine keeps it: a new review screen does not ask again
    final calls = api.clarityCalls;
    await pumpReview(tester, api);
    expect(api.clarityCalls, calls);
    expect(find.byKey(const Key('shortened-offer')), findsNothing);
    // dismissed by an older app version (its setting) counts too
    final again = demoApi()..clarityJson = shortened();
    await pumpReview(tester, again, prefs: {'clarity_dismissed_j_done': true});
    expect(again.clarityCalls, 0);
    expect(find.byKey(const Key('shortened-offer')), findsNothing);
  });

  testWidgets('no offer when nothing was shortened or no language model answers', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    expect(api.clarityCalls, 1);
    expect(find.byKey(const Key('shortened-offer')), findsNothing);
    final down = demoApi()..clarityJson = null;
    await pumpReview(tester, down);
    expect(find.byKey(const Key('shortened-offer')), findsNothing);
    expect(find.byKey(const Key('apply-error')), findsNothing);
  });
}

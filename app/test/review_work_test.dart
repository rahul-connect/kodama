// Watch & review follow-ups (docs/API.md "Watch & review follow-ups"): a suggested fix for every possible problem
// ("Suggested fix:" + pencil, a reason under "Keep the original"), one status icon per row, the grey "matching
// voices" line, and the review work saved in the engine: fixes, marks, drafts survive going back to the Library, a
// new review screen and an engine restart; Apply clears the list; the Library card says "n fixes waiting".
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';

import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/features/review/presentation/review_panel.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show pumpQueue, settle, text;
import 'quick_fix_test.dart' show tapKey;
import 'review_helpers.dart';
import 'review_screen_test.dart' show pumpReview;

Map<String, dynamic> line(int id) => demoLines().firstWhere((l) => l['id'] == id);

FakeEngineApi problemsApi() {
  final api = demoApi();
  api.lineJson[3] // line 4: doesn't sound like Aoki
    ..['flags'] = ['voice_mismatch']
    ..['checks'] = ['voice_mismatch']
    ..['suggested_fix'] = {
      'kind': 'redub_voice',
      'label': "Re-dub in Aoki's voice",
      'fields': {'new_take': true, 'voice_bank': true}
    };
  api.lineJson[2]['suggested_fix'] = { // line 3: several people at once
      'kind': 'keep_original',
      'label': 'Keep the original',
      'fields': {'skip': true},
      'reason': "Several people speak at once, which can't be copied well."
    };
  return api;
}

/// Close whatever screen is open (its providers and memory go with it).
Future<void> close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await settle(tester);
}

Future<void> wait(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 1200)); // the draft is saved ~1 s after typing stops
  await settle(tester);
}

void main() {
  testWidgets('every possible problem gets "Suggested fix:" with a pencil; Keep the original says why', (tester) async {
    final api = problemsApi();
    await pumpReview(tester, api);
    await openLine(tester, 4);
    await tapKey(tester, 'fix-4');
    expect(text(tester, 'problems-4'), "Possible problem: doesn't sound like Aoki");
    expect(find.text('Suggested fix:'), findsOneWidget);
    final b = tester.widget<AppButton>(find.byKey(const Key('suggested-4')));
    expect(b.icon, CupertinoIcons.pencil);
    expect(find.descendant(of: find.byKey(const Key('suggested-4')), matching: find.text("Re-dub in Aoki's voice")),
        findsOneWidget);
    expect(find.byKey(const Key('suggested-why-4')), findsNothing);
    await tapKey(tester, 'suggested-4');
    expect(find.byKey(const Key('pending-4')), findsOneWidget);
    await tab(tester, 'fixes');
    await tapKey(tester, 'apply');
    final patch = api.patches.single.firstWhere((c) => c['id'] == 4);
    expect(patch['voice_bank'], isTrue);
    expect(patch['new_take'], isTrue);

    await close(tester);
    await pumpReview(tester, problemsApi());
    await openLine(tester, 3);
    await tapKey(tester, 'fix-3');
    expect(text(tester, 'suggested-why-3'), "Several people speak at once, which can't be copied well.");
  });

  testWidgets('one status icon per row: fix waiting, fixed (grey / orange), possible problem, nothing', (tester) async {
    final api = demoApi()..clarityJson = {
      'checked': 4,
      'requests': 1,
      'model': 'm',
      'lines': [
        {'id': 4, 'sub_text': 'Ryuhei Sawamura?', 'dub_text': 'Sawamura…?', 'problems': ['name_lost'], 'proposal': null},
      ],
    };
    api.lineJson[2]['versions'] = 1; // line 3: fixed, still too long
    api.lineJson.add({
      'id': 5, 'start': 60.0, 'end': 61.0, 'sub_text': 'Here too?', 'dub_text': 'Here too?', 'character': 'Ippo',
      'skip': false, 'flags': <String>[], 'warnings': <String>[], 'heard': null, 'versions': 2,
    });
    await pumpReview(tester, api);
    // line 1: a minor hint only → nothing
    for (final k in ['pending', 'fixed', 'problem']) {
      expect(find.byKey(Key('$k-1')), findsNothing, reason: k);
    }
    // line 4: shortened too much (the clarity check, no engine check) → the circle, and its Fix menu says so
    expect(find.byKey(const Key('problem-4')), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is MacosTooltip && w.message == 'Possible problem'), findsWidgets);
    // fixed: grey when fine, orange when a possible problem remains
    expect(tester.widget<FixedIcon>(find.byKey(const Key('fixed-5'))).problem, isFalse);
    expect(tester.widget<FixedIcon>(find.byKey(const Key('fixed-3'))).problem, isTrue);
    expect(find.byKey(const Key('problem-3')), findsNothing); // only one icon
    // a fix waiting: only the blue pencil
    await openLine(tester, 2);
    await tapKey(tester, 'fix-2');
    await tapKey(tester, 'suggested-2');
    expect(find.byKey(const Key('pending-2')), findsOneWidget);
    expect(find.byKey(const Key('fixed-2')), findsNothing);
    expect(find.byKey(const Key('problem-2')), findsNothing);
  });

  testWidgets('given voices: one grey line with Change… instead of orange warnings', (tester) async {
    final api = demoApi()
      ..voicesNoteJson = {
        'message': '3 minor characters had too little speech to copy, so Kodama gave them matching voices.',
        'characters': ['Yagi', 'Referee', 'Announcer'],
      };
    await pumpReview(tester, api);
    expect(find.text('3 minor characters had too little speech to copy, so Kodama gave them matching voices.'),
        findsOneWidget);
    expect(find.byKey(const Key('voices-note-change')), findsOneWidget);
    expect(find.textContaining('Only 2.7 s'), findsNothing);
    expect(find.textContaining('⚠'), findsNothing);
  });

  testWidgets('fixes, marks and a half-typed text are kept: Library and back, an engine restart; Apply clears them',
      (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    // a suggested fix, an edited text, a mark, a dismissed offer and a half-typed text
    await openLine(tester, 2);
    await tapKey(tester, 'fix-2');
    await tapKey(tester, 'suggested-2');
    await openLine(tester, 4);
    await tapKey(tester, 'fix-4');
    await tapKey(tester, 'fixmenu-4-edit');
    await tester.enterText(find.byKey(const Key('edit-text')), 'See you later, Haru.');
    await tapKey(tester, 'edit-save');
    await tapKey(tester, 'mark-4');
    await openLine(tester, 3);
    await tapKey(tester, 'fix-3');
    await tapKey(tester, 'fixmenu-3-edit');
    await tester.enterText(find.byKey(const Key('edit-text')), 'Now pick o');
    await wait(tester);
    // saved in the engine the moment it changed
    final saved = api.reviewSaved['j_done']!;
    expect((saved['fixes'] as Map).keys, unorderedEquals(['2', '4']));
    expect((saved['fixes'] as Map)['4'], {'dub_text': 'See you later, Haru.'});
    expect(saved['marks'], [4]);
    expect(saved['drafts'], {'3': 'Now pick o'});

    // back to the Library: "2 fixes waiting" under the title, no dialog
    await close(tester);
    await pumpQueue(tester, api: api);
    expect(text(tester, 'fixes-waiting-j_done'), '2 fixes waiting');

    // Watch & review opens again (nothing kept in app memory): everything is back, the editor too
    await close(tester);
    await pumpReview(tester, api);
    expect(find.byKey(const Key('pending-2')), findsOneWidget);
    expect(find.byKey(const Key('pending-4')), findsOneWidget);
    expect(find.byKey(const Key('marked-4')), findsOneWidget);
    expect(tester.widget<MacosTextField>(find.byKey(const Key('edit-text'))).controller!.text, 'Now pick o');
    expect(find.text('Fixes (2)'), findsOneWidget);

    // the engine restarts: a new engine, the same job database
    final restarted = demoApi()..reviewSaved.addAll(api.reviewSaved);
    await close(tester);
    await pumpReview(tester, restarted);
    expect(find.byKey(const Key('pending-2')), findsOneWidget);
    expect(find.byKey(const Key('marked-4')), findsOneWidget);
    await tab(tester, 'fixes');
    expect(find.text('Wrong words → "See you later, Haru."'), findsOneWidget);
    // ✕ removes it from the saved list too
    await tapKey(tester, 'fixrow-remove-4');
    await settle(tester);
    expect((restarted.reviewSaved['j_done']!['fixes'] as Map).keys, ['2']);

    // Apply: the list is cleared (the mark stays)
    await tapKey(tester, 'apply');
    await settle(tester);
    expect(restarted.redubs, isNotEmpty);
    expect(restarted.fixesWaiting('j_done'), 0);
    expect(restarted.reviewSaved['j_done']!['marks'], [4]);
    expect(restarted.reviewSaved['j_done']!['drafts'], isEmpty);
    await close(tester);
    await pumpReview(tester, restarted);
    expect(find.text('Fixes (2)'), findsNothing);
    expect(find.byKey(const Key('pending-4')), findsNothing);
  });

  testWidgets('a voice-bank fix keeps voice_bank: Fixes tab by the button name, saved, restored, sent', (tester) async {
    final api = problemsApi();
    await pumpReview(tester, api);
    await openLine(tester, 4);
    await tapKey(tester, 'fix-4');
    await tapKey(tester, 'suggested-4');
    final saved = (api.reviewSaved['j_done']!['fixes'] as Map)['4'] as Map;
    expect(saved, {'new_take': true, 'voice_bank': true, 'suggested': "Re-dub in Aoki's voice"});
    await tab(tester, 'fixes');
    expect(find.text("Re-dub in Aoki's voice"), findsOneWidget);
    expect(find.textContaining('new take'), findsNothing);

    // a fix waiting from before (saved without the button name) still says what it does and keeps voice_bank
    await close(tester);
    final older = problemsApi()
      ..reviewSaved['j_done'] = {
        'fixes': {
          '4': {'new_take': true, 'voice_bank': true},
          '2': {'new_take': true, 'more_room': true},
          '3': {'lower_original': true},
        },
      };
    await pumpReview(tester, older);
    await tab(tester, 'fixes');
    expect(find.text("Re-dub in Aoki's voice"), findsOneWidget);
    expect(find.text('Re-dub with more time'), findsOneWidget);
    expect(find.text('Lower the original voice'), findsOneWidget);
    await tapKey(tester, 'apply');
    await settle(tester);
    final patch = older.patches.single.firstWhere((c) => c['id'] == 4);
    expect(patch, {'id': 4, 'new_take': true, 'voice_bank': true}); // never the button name
  });

  testWidgets('choosing a suggested fix highlights no chip', (tester) async {
    await pumpReview(tester, problemsApi());
    await openLine(tester, 4);
    await tapKey(tester, 'fix-4');
    for (final k in ['wrong_voice', 'wrong_words', 'too_fast', 'cut_off', 'wrong_emotion', 'keep_original']) {
      expect(tester.widget<AppButton>(find.byKey(Key('fixmenu-4-$k'))).secondary, isTrue, reason: k);
    }
  });

  testWidgets('Cancel in the editor drops the half-typed text', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await openLine(tester, 3);
    await tapKey(tester, 'fix-3');
    await tapKey(tester, 'fixmenu-3-edit');
    await tester.enterText(find.byKey(const Key('edit-text')), 'Now pick');
    await wait(tester);
    expect(api.reviewSaved['j_done']!['drafts'], {'3': 'Now pick'});
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(api.reviewSaved['j_done']!['drafts'], isEmpty);
  });
}

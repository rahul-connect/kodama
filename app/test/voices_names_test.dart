// v1.0.5 voice accuracy in Watch & review: names are labels ("Voice N" when the speaker is not known for sure), the
// "Show character names" toggle (list menu + Settings, one saved setting for every video), a new name saved without a
// re-dub, and "Re-voice with original voices" for an older dub (the GPU estimate shown first).
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/features/review/presentation/review_screen.dart';
import 'package:kodama/features/settings/presentation/settings_screen.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'quick_fix_test.dart' show fixLine, tapKey;
import 'queue_screen_test.dart' show fakeScope, settle, text;
import 'review_helpers.dart';
import 'review_screen_test.dart' show pumpReview;

bool showNames(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(ReviewView))).read(prefsProvider).showNames;

void main() {
  testWidgets('a speaker not known for sure shows as "Voice N"; a misnamed line keeps its label until renamed',
      (tester) async {
    final api = demoApi();
    api.lineJson[0]['label'] = 'Voice 1'; // Kamogawa was a low-confidence guess
    api.lineJson[1]['label'] = 'Aoki';
    await pumpReview(tester, api);
    expect(text(tester, 'char-1'), 'Voice 1');
    expect(text(tester, 'char-2'), 'Aoki');
    // v1.0.8: Wrong voice → a character re-dubs the line in that character's voice
    await fixLine(tester, 1, 'wrong_voice');
    await tapKey(tester, 'voice-Aoki');
    expect(text(tester, 'char-1'), 'Aoki');
    expect(await pendingCount(tester), '1 fix waiting · 1 line to re-dub');
    await tapKey(tester, 'apply');
    await settle(tester);
    expect(api.patches.single, [{'id': 1, 'character': 'Aoki', 'voice_bank': true}]);
    expect(api.redubs.single, [1]);
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('"Show character names" off in the list menu hides the name column everywhere; Fix and Ask still work',
      (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    expect(find.byKey(const Key('char-1')), findsOneWidget);
    expect(showNames(tester), isTrue); // default on
    await pickMenu(tester, 'line-filter', 'names');
    expect(showNames(tester), isFalse); // saved for every video
    expect(find.byKey(const Key('char-1')), findsNothing);
    expect(find.byKey(const Key('char-2')), findsNothing);
    expect(find.text('Kamogawa'), findsNothing);
    // Fix still works
    await fixLine(tester, 3, 'keep_original');
    expect(find.byKey(const Key('pending-3')), findsOneWidget);
    // Ask Kodama still opens
    await tester.tap(find.byKey(const Key('ask-open')));
    await settle(tester);
    expect(find.byKey(const Key('ask-kodama')), findsOneWidget);
    // back on from the same menu
    await tab(tester, 'lines');
    await pickMenu(tester, 'line-filter', 'names');
    expect(find.byKey(const Key('char-1')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the same setting in Settings → General → Review; Watch & review follows it', (tester) async {
    final scope = await fakeScope(api: demoApi());
    await tester.binding.setSurfaceSize(const Size(1100, 3200));
    await tester.pumpWidget(ProviderScope(
      retry: (_, _) => null,
      overrides: scope,
      child: const MacosApp(home: SettingsView(), debugShowCheckedModeBanner: false),
    ));
    await settle(tester);
    await tester.tap(find.byKey(const Key('show-names')));
    await settle(tester);
    final c = ProviderScope.containerOf(tester.element(find.byType(SettingsView)));
    expect(c.read(prefsProvider).showNames, isFalse);
  });

  testWidgets('Watch & review follows the saved setting (off): no name column', (tester) async {
    await pumpReview(tester, demoApi(), prefs: {'show_names': false});
    expect(find.byKey(const Key('char-1')), findsNothing);
    expect(find.byKey(const Key('jump-1')), findsOneWidget); // the line is there
  });

  testWidgets('an older dub: "Re-voice with original voices" shows the GPU estimate first, then re-dubs', (tester) async {
    final api = demoApi();
    api.lineJson[0]['revoice'] = true;
    api.lineJson[2]['revoice'] = true;
    await pumpReview(tester, api);
    // v1.0.8: no banner; the list's "⋯" menu has it with the count, the estimate first
    expect(find.byKey(const Key('revoice-offer')), findsNothing);
    await pickMenu(tester, 'list-more', 'revoice');
    expect(find.text('Re-voice with original voices (2 lines)'), findsOneWidget);
    expect(text(tester, 'batch-estimate'), contains('About 6 min'));
    expect(api.revoiced, isEmpty);
    await tester.tap(find.byKey(const Key('batch-go')));
    await settle(tester);
    expect(api.revoiced, ['j_done']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a dub made with original voices offers nothing', (tester) async {
    await pumpReview(tester, demoApi());
    expect(find.byKey(const Key('revoice-offer')), findsNothing);
    expect(find.byKey(const Key('list-more')), findsNothing); // no batch action: no "⋯" menu
  });
}

// v1.0.8 Watch & review fixes: the Fixes list is never empty while fixes wait; name-only changes are saved at once
// and counted apart in the bottom bar; Wrong voice → a character re-dubs the line in that voice (also a waiting
// label-only fix saved by 1.0.5–1.0.7); no suggestion banners above the lines (the "⋯" menu has the batch actions);
// Dark: a menu never changes the window background, and "Search lines" can be read.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kodama/core/ui/brand.dart';
import 'package:kodama/features/review/application/review_controller.dart';
import 'package:kodama/features/review/presentation/review_screen.dart';
import 'package:macos_ui/macos_ui.dart';
// ignore: implementation_imports
import 'package:macos_ui/src/layout/wallpaper_tinting_settings/global_wallpaper_tinting_settings.dart';

import 'dark_screens_test.dart' show close, go, pumpApp;
import 'fakes.dart';
import 'queue_screen_test.dart' show settle, text;
import 'quick_fix_test.dart' show fixLine, tapKey;
import 'review_helpers.dart';
import 'review_screen_test.dart' show pumpReview;

Review controller(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(ReviewView))).read(reviewProvider('j_done').notifier);

double _lum(Color c) {
  double ch(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
}

double contrast(Color a, Color b) {
  final x = _lum(a), y = _lum(b);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

void main() {
  tearDown(() => Brand.isDark = false);

  testWidgets('Fixes tab: empty text without the seek bar; a fix shows at once and goes at once', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await tab(tester, 'fixes');
    expect(find.text('No fixes yet. Open a line and choose Fix.'), findsOneWidget);
    expect(find.textContaining('seek bar'), findsNothing);
    await tab(tester, 'lines');
    await fixLine(tester, 3, 'keep_original');
    await tab(tester, 'fixes');
    expect(find.text('No fixes yet. Open a line and choose Fix.'), findsNothing);
    expect(find.text('Keep the original voice'), findsOneWidget);
    await tapKey(tester, 'fixrow-remove-3');
    expect(find.text('Keep the original voice'), findsNothing);
    expect(find.text('No fixes yet. Open a line and choose Fix.'), findsOneWidget);
  });

  testWidgets('a name-only change is saved at once: "1 name change, no re-dub needed", nothing waits', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    controller(tester).addFixes({2: const LineFix(character: 'Aoki')});
    await settle(tester);
    expect(api.patches.single, [{'id': 2, 'character': 'Aoki'}]);
    expect(api.redubs, isEmpty);
    expect(text(tester, 'char-2'), 'Aoki');
    await tab(tester, 'fixes');
    expect(find.descendant(of: find.byKey(const Key('names-saved')), matching: find.text('1 name change, no re-dub needed')), findsOneWidget);
    expect(find.byKey(const Key('pending-count')), findsNothing); // nothing waits for Apply
    // with a re-dub fix waiting, both are counted apart
    await tab(tester, 'lines');
    await fixLine(tester, 3, 'keep_original');
    await tab(tester, 'fixes');
    expect(text(tester, 'pending-count'), '1 fix waiting · 1 line to re-dub');
    expect(find.descendant(of: find.byKey(const Key('names-saved')), matching: find.text('1 name change, no re-dub needed')), findsOneWidget);
  });

  testWidgets('a waiting "Wrong voice → name" saved as a name only (1.0.5–1.0.7) becomes a re-dub in that voice',
      (tester) async {
    final api = demoApi();
    api.reviewSaved['j_done'] = {
      'fixes': {'1': {'character': 'Aoki'}},
    };
    await pumpReview(tester, api);
    expect(find.byKey(const Key('pending-1')), findsOneWidget); // the blue pencil
    await tab(tester, 'fixes');
    expect(find.text("Re-dub in Aoki's voice"), findsOneWidget);
    expect(text(tester, 'pending-count'), '1 fix waiting · 1 line to re-dub');
    await tapKey(tester, 'apply');
    await settle(tester);
    expect(api.patches.single, [{'id': 1, 'character': 'Aoki', 'voice_bank': true}]);
    expect(api.redubs.single, [1]);
  });

  testWidgets('no suggestion banners above the lines; "AI suggests checking (n)" is always in the filter',
      (tester) async {
    final api = demoApi()
      ..speakersJson = {
        'source': 'none',
        'warning': {'message': 'Speakers could not be identified.', 'action': 'Add a key.'},
      };
    api.lineJson[0]['revoice'] = true;
    api.improveJson = {'count': 2, 'line_ids': [1, 2], 'model': 'gemini-3.8-flash', 'grade': 'best'};
    await pumpReview(tester, api); // "Show AI quality hints in the list" is off
    for (final k in ['shortened-offer', 'speaker-notice', 'speaker-warning', 'revoice-offer', 'improve-offer', 'named-again']) {
      expect(find.byKey(Key(k)), findsNothing, reason: k);
    }
    // the filter item is there with the count, hints off
    await tester.tap(find.descendant(of: find.byKey(const Key('line-filter')), matching: find.byType(MacosPulldownButton)));
    await settle(tester);
    expect(find.textContaining('AI suggests checking ('), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await settle(tester);
    // the batch actions, with their counts, in the "⋯" menu
    await tester.tap(find.descendant(of: find.byKey(const Key('list-more')), matching: find.byType(MacosPulldownButton)));
    await settle(tester);
    expect(find.textContaining('Improve 2 lines with Gemini 3.8 Flash'), findsOneWidget);
    expect(find.textContaining('Re-voice with original voices (1 line)'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await settle(tester);
    // Cancel in the confirmation starts nothing
    await pickMenu(tester, 'list-more', 'improve');
    await tester.tap(find.byKey(const Key('batch-cancel')));
    await settle(tester);
    expect(api.improved, isEmpty);
  });

  testWidgets('voice flags name no character', (tester) async {
    final api = demoApi();
    api.lineJson[1]
      ..['flags'] = ['weak_voice_match']
      ..['checks'] = ['weak_voice_match'];
    await pumpReview(tester, api);
    await openLine(tester, 2);
    await tapKey(tester, 'fix-2');
    expect(text(tester, 'problems-2'), "Possible problem: doesn't sound like the original speaker");
  });

  testWidgets('Dark: opening a menu keeps the window background (macOS grey, never navy); Search lines readable',
      (tester) async {
    final api = demoApi();
    final c = await pumpApp(tester, api);
    await go(tester, c, '/review/j_done');
    expect(find.byType(ReviewScreen), findsOneWidget);
    expect(Brand.isDark, isTrue);
    expect(MacosTheme.of(tester.element(find.byType(ReviewScreen))).canvasColor, Brand.darkWindow);
    expect(Brand.darkWindow, isNot(Brand.darkCanvas));
    await tester.tap(find.descendant(of: find.byKey(const Key('line-filter')), matching: find.byType(MacosPulldownButton)));
    await settle(tester);
    // while the menu is open macos_ui stops the see-through background and paints the canvas colour instead
    expect(GlobalWallpaperTintingSettings.isWallpaperTintingEnabled, isFalse);
    final areas = tester.widgetList<WallpaperTintedArea>(find.byType(WallpaperTintedArea));
    expect(areas, isNotEmpty);
    for (final a in areas) {
      expect(a.backgroundColor, isNot(Brand.darkCanvas), reason: 'navy behind an open menu');
    }
    await tester.tapAt(const Offset(5, 5));
    await settle(tester);
    // the "Search lines" placeholder: WCAG AA on the field
    final field = tester.widget<MacosSearchField<void>>(find.byKey(const Key('line-search')));
    expect(field.placeholderStyle?.color, Brand.placeholder.color);
    expect(contrast(field.placeholderStyle!.color!, Brand.darkSidebar), greaterThanOrEqualTo(4.5));
    expect(tester.takeException(), isNull);
    await close(tester);
  });
}


import 'package:aidub_studio/app/router.dart';
import 'package:aidub_studio/app/window.dart';
import 'package:aidub_studio/features/review/data/dub_player.dart';
import 'package:aidub_studio/features/review/presentation/review_screen.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle, text;

/// The review of job [id] alone (no window chrome), at [size].
final clips = FakeClipPlayer();

Future<FakePlayer> pumpReview(WidgetTester tester, FakeEngineApi api, {String id = 'j_done', Size size = const Size(1500, 950)}) async {
  final player = FakePlayer();
  await tester.binding.setSurfaceSize(size);
  final scope = await fakeScope(api: api);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: [...scope, playerFactoryProvider.overrideWithValue(() => player), clipPlayerProvider.overrideWithValue(clips)],
    child: MacosApp(home: MacosWindow(child: ReviewView(jobId: id)), debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
  await tester.pump(const Duration(milliseconds: 300)); // the re-dub estimate is debounced
  await settle(tester);
  return player;
}

void main() {
  testWidgets('player: opens the dub with its default tracks; lines with flags; click a line to jump', (tester) async {
    final api = demoApi();
    final p = await pumpReview(tester, api);
    expect(p.calls.take(3), ['open /Users/me/Movies/AI Dub Studio/Hajime_no_Ippo_sample [EN dub].mkv', 'audio 0', 'subs 0']);
    // side by side when wide
    expect(tester.getTopLeft(find.byKey(const Key('lines'))).dx, greaterThan(tester.getTopRight(find.byKey(const Key('video'))).dx));
    // flags in plain words, what was heard for unclear words
    expect(find.byKey(const Key('flag-2-wrong_words')), findsOneWidget);
    expect(find.text('⚠ Possible problem: words not clear'), findsOneWidget); // a small warning, not a button
    expect(find.text("⚠ Possible problem: doesn't sound like the character"), findsOneWidget); // two checks, one note
    expect(find.text('Heard: "Four times, Erky."'), findsOneWidget);
    // chapters, audio, subtitles menus; partial marker only for partial dubs
    expect(find.byKey(const Key('chapters')), findsOneWidget);
    expect(find.byKey(const Key('audio')), findsOneWidget);
    expect(find.byKey(const Key('partial-marker')), findsNothing);

    await tester.tap(find.byKey(const Key('jump-3')));
    await settle(tester);
    expect(p.calls.last, 'seek 12.90'); // 12.0 - 0.3 + 1.2 offset
    p.moveTo(const Duration(milliseconds: 13200));
    await settle(tester);
    expect(text(tester, 'time'), startsWith('0:13'));

    // only flagged lines
    await tester.tap(find.byKey(const Key('only-flagged')));
    await settle(tester);
    expect(find.byKey(const Key('line-1')), findsNothing);
    expect(find.byKey(const Key('line-2')), findsOneWidget);
    expect(find.text('Only flagged lines (2)'), findsOneWidget);

    // minor hints are hidden until asked for; then they count as flagged too
    expect(find.byKey(const Key('hint-2-inconsistent_voice')), findsNothing);
    await tester.tap(find.byKey(const Key('show-hints')));
    await settle(tester);
    expect(find.byKey(const Key('hint-2-inconsistent_voice')), findsOneWidget);
    expect(find.byKey(const Key('line-1')), findsOneWidget);
    expect(find.text('Only flagged lines (3)'), findsOneWidget);
  });

  testWidgets('play a line alone: the original voice, then back to the dub track', (tester) async {
    final p = await pumpReview(tester, demoApi());
    p.calls.clear();
    await tester.tap(find.byKey(const Key('play-orig-2')));
    await settle(tester);
    expect(p.calls, ['audio 1', 'seek 6.15', 'play']); // Japanese track, from just before the line
    p.moveTo(const Duration(milliseconds: 7900)); // past the line's end (6.4 + 1.2 + 0.25)
    await settle(tester);
    expect(p.calls.sublist(3), ['pause', 'audio 0']);
    p.calls.clear();
    await tester.tap(find.byKey(const Key('play-dub-2')));
    await settle(tester);
    expect(p.calls, ['audio 0', 'seek 6.15', 'play']);
  });

  testWidgets('fixes are collected, then one Apply re-dubs only those lines', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    expect(find.byKey(const Key('apply-bar')), findsNothing);

    // line 2: new text + the name's pronunciation for the series
    await tester.tap(find.byKey(const Key('fix-2')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('fixmenu-2-edit')));
    await settle(tester);
    await tester.enterText(find.byKey(const Key('edit-text')), 'Four times, Aoki.');
    await tester.enterText(find.byKey(const Key('edit-say-Aoki')), 'Ah-oh-kee');
    await tester.tap(find.byKey(const Key('edit-save')));
    await settle(tester);
    expect(text(tester, 'dub-2'), 'Four times, Aoki.');
    expect(find.byKey(const Key('pending-2')), findsOneWidget);

    // line 3: keep the original voice; line 4: another character
    await tester.tap(find.byKey(const Key('fix-3')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('fixmenu-3-edit')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('edit-keep')));
    await tester.tap(find.byKey(const Key('edit-save')));
    await settle(tester);
    expect(find.text('(the original voice is kept)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('fix-4')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('fixmenu-4-edit')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('edit-character')));
    await settle(tester);
    await tester.tap(find.text('Kamogawa').last);
    await settle(tester);
    await tester.tap(find.byKey(const Key('edit-save')));
    await tester.pump(const Duration(milliseconds: 300));
    await settle(tester);
    expect(text(tester, 'char-4'), 'Kamogawa');

    // 3 line fixes + 1 name; the name also re-dubs its line (2): lines 2, 3, 4 in one run
    expect(text(tester, 'pending-count'), '4 fixes waiting · 3 lines to re-dub');
    expect(text(tester, 'estimate'), startsWith('About 9 min: GPU setup ~6 min'));
    expect(api.estimates.last, [2, 3, 4]);

    await tester.tap(find.byKey(const Key('apply')));
    await settle(tester);
    expect(api.patches.single, [
      {'id': 2, 'dub_text': 'Four times, Aoki.'},
      {'id': 3, 'skip': true},
      {'id': 4, 'character': 'Kamogawa'},
    ]);
    expect(api.nameSets.single, {'Aoki': 'Ah-oh-kee'});
    expect(api.redubs.single, [2, 3, 4]);
    expect(find.byKey(const Key('redub-banner')), findsOneWidget);
    // saved in the engine: still shown as waiting until the re-dub is done
    expect(find.byKey(const Key('pending-3')), findsOneWidget);
  });

  testWidgets('discard and undo drop the fixes', (tester) async {
    final api = demoApi();
    await pumpReview(tester, api);
    await tester.tap(find.byKey(const Key('fix-1')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('fixmenu-1-edit')));
    await settle(tester);
    await tester.enterText(find.byKey(const Key('edit-text')), 'Something else.');
    await tester.tap(find.byKey(const Key('edit-save')));
    await settle(tester);
    expect(find.byKey(const Key('apply-bar')), findsOneWidget);
    await tester.tap(find.byKey(const Key('discard')));
    await tester.pump(const Duration(milliseconds: 300));
    await settle(tester);
    expect(find.byKey(const Key('pending-1')), findsNothing);
    expect(find.byKey(const Key('apply')), findsNothing);
    // undo brings the discarded fix back; undo again goes back to no fixes
    await tester.tap(find.byKey(const Key('undo')));
    await tester.pump(const Duration(milliseconds: 300));
    await settle(tester);
    expect(text(tester, 'dub-1'), 'Something else.');
    await tester.tap(find.byKey(const Key('undo')));
    await tester.pump(const Duration(milliseconds: 300));
    await settle(tester);
    expect(find.byKey(const Key('apply-bar')), findsNothing);
    expect(api.redubs, isEmpty);
  });

  testWidgets('partial dub: marker where the dub ends; later lines say "Not dubbed yet"', (tester) async {
    await pumpReview(tester, demoApi(), id: 'j_part');
    expect(find.byKey(const Key('partial-marker')), findsOneWidget);
    expect(find.byKey(const Key('partial-note')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('line-4')), matching: find.text('Not dubbed yet')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('line-1')), matching: find.text('Not dubbed yet')), findsNothing);
  });

  testWidgets('review at the minimum window size: video above the lines, nothing overflows', (tester) async {
    // the content area of the smallest window: minus the sidebar (200) and the toolbar (52)
    final size = Size(AppWindow.minSize.width - 200, AppWindow.minSize.height - 52);
    await pumpReview(tester, demoApi(), size: size);
    expect(tester.getTopLeft(find.byKey(const Key('lines'))).dy, greaterThan(tester.getBottomLeft(find.byKey(const Key('video'))).dy));
    await tester.tap(find.byKey(const Key('fix-2')));
    await settle(tester);
    await tester.ensureVisible(find.byKey(const Key('fixmenu-2-describe')));
    await settle(tester);
    expect(find.byKey(const Key('fixmenu-2-wrong_voice')), findsOneWidget);
    await tester.tap(find.byKey(const Key('fixmenu-2-edit')));
    await settle(tester);
    expect(find.byKey(const Key('edit-text')), findsOneWidget);
  });

  for (final (label, size) in [('minimum', AppWindow.minSize), ('wide', const Size(1700, 1050))]) {
    testWidgets('every screen at the $label window size: nothing overflows', (tester) async {
      await tester.binding.setSurfaceSize(size);
      final scope = await fakeScope(
          api: demoApi(),
          keys: FakeKeysStore()..values['gemini'] = 'k',
          desktop: FakeDesktop(picked: ['/Users/me/Videos/[Group] A very long series name that goes on - 08 (1080p).mkv']),
          prefs: {'setup_done': true});
      final container = ProviderContainer(
          overrides: [...scope, playerFactoryProvider.overrideWithValue(FakePlayer.new)], retry: (_, _) => null);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MacosApp.router(routerConfig: container.read(routerProvider), debugShowCheckedModeBanner: false),
      ));
      final router = container.read(routerProvider);
      await settle(tester);
      await tester.tap(find.byKey(const Key('add-videos'))); // staged file with the clip fields open
      await settle(tester);
      await tester.tap(find.byKey(const Key('only-clip')));
      await settle(tester);
      expect(find.byKey(const Key('clip-start')), findsOneWidget);
      for (final path in ['/library', '/settings', '/review/j_done', '/review/j_part', '/setup']) {
        router.go(path);
        await settle(tester);
      }
      // wizard steps 2 and 3
      await tester.tap(find.byKey(const Key('next')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('next')));
      await settle(tester);
      expect(find.byKey(const Key('key-gemini')), findsOneWidget);
      await tester.pumpWidget(const SizedBox()); // stops the library's periodic refresh
      container.dispose();
      await tester.pump();
    });
  }
}

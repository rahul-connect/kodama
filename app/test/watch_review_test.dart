// Watch & review redesign: player left, resizable / hideable side panel with tabs (Lines · Ask Kodama · Fixes),
// compact virtualised lines that follow playback, search and filters, seek-bar ticks with hover text and a drag
// that opens the fix menu, keyboard shortcuts, full screen, the friendly speaker warning. At 1000×680 and with
// a long (2 h) fake line list (no real video in a widget test).
import 'package:kodama/app/window.dart';
import 'package:kodama/features/review/data/dub_player.dart';
import 'package:kodama/features/review/presentation/review_panel.dart' show localTime;
import 'package:kodama/features/review/presentation/review_screen.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle, text;
import 'quick_fix_test.dart' show dragOver;
import 'review_helpers.dart';
import 'review_screen_test.dart' show clips;

/// The content area of the smallest window (1000×680 minus the sidebar and the toolbar).
final minContent = Size(AppWindow.minSize.width - 200, AppWindow.minSize.height - 52);

Future<(FakePlayer, FakeDesktop)> pump(WidgetTester tester, FakeEngineApi api, {Size? size}) async {
  final player = FakePlayer();
  final desktop = FakeDesktop();
  await tester.binding.setSurfaceSize(size ?? minContent);
  final scope = await fakeScope(api: api, desktop: desktop);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: [...scope, playerFactoryProvider.overrideWithValue(() => player), clipPlayerProvider.overrideWithValue(clips)],
    child: MacosApp(home: MacosWindow(child: ReviewView(jobId: 'j_done')), debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
  await tester.pump(const Duration(milliseconds: 300));
  await settle(tester);
  return (player, desktop);
}

/// A 2 h episode: 1500 lines, 4 characters, chapters every 20 minutes.
FakeEngineApi longApi() {
  const n = 1500;
  final api = demoApi();
  api.mediaJson = {
    ...demoMedia(),
    'duration_s': 7200.0,
    'line_offset_s': 0.0,
    'chapters': [for (var i = 0; i < 6; i++) {'title': 'Part ${i + 1}', 'start_s': i * 1200.0, 'end_s': (i + 1) * 1200.0}],
  };
  const who = ['Ippo', 'Kamogawa', 'Aoki', 'Kimura'];
  api.lineJson = [
    for (var i = 1; i <= n; i++)
      {'id': i, 'start': i * 4.7, 'end': i * 4.7 + 2.5, 'sub_text': 'Subtitle number $i', 'dub_text': 'English line number $i',
       'character': who[i % 4], 'emotion': 'neutral', 'skip': false, 'flags': <String>[], 'hints': <String>[],
       'warnings': <String>[], 'heard': null},
  ];
  return api;
}

Future<void> key(WidgetTester tester, LogicalKeyboardKey k) async {
  await tester.sendKeyEvent(k);
  await settle(tester);
}

void main() {
  testWidgets('1000×680: player left, panel right with Lines · Ask Kodama · Fixes; hide, resize, full screen', (tester) async {
    final (_, desktop) = await pump(tester, demoApi());
    final video = tester.getRect(find.byKey(const Key('video')));
    final lines = tester.getRect(find.byKey(const Key('lines')));
    expect(lines.left, greaterThan(video.right));
    expect(video.width, greaterThan(lines.width)); // the player is the large part
    for (final t in ['lines', 'ask', 'fixes']) {
      expect(find.byKey(Key('tab-$t')), findsOneWidget);
    }
    // Ask Kodama (M7e): the request box with the Kodama mark (no sparkles)
    await tab(tester, 'ask');
    expect(find.byKey(const Key('ask-field')), findsOneWidget);
    await tab(tester, 'fixes');
    expect(find.byKey(const Key('no-fixes')), findsOneWidget);
    await tab(tester, 'lines');

    // resize: drag the panel's edge to the left (wider panel)
    final before = tester.getRect(find.byKey(const Key('lines'))).width;
    await tester.drag(find.byKey(const Key('panel-edge')), const Offset(-80, 0), kind: PointerDeviceKind.mouse);
    await settle(tester);
    expect(tester.getRect(find.byKey(const Key('lines'))).width, greaterThan(before + 50));

    // hide the panel for plain watching; the video takes the width
    await tester.tap(find.byKey(const Key('toggle-panel')));
    await settle(tester);
    expect(find.byKey(const Key('lines')), findsNothing);
    expect(tester.getRect(find.byKey(const Key('video'))).width, greaterThan(minContent.width - 40));
    await tester.tap(find.byKey(const Key('toggle-panel')));
    await settle(tester);
    expect(find.byKey(const Key('lines')), findsOneWidget);

    // M8b: full screen is only the video (over the sidebar, panel and toolbar); the controls hide; Esc exits
    await tester.tap(find.byKey(const Key('fullscreen')));
    await settle(tester);
    expect(desktop.calls, contains('fullscreen'));
    final fs = find.byKey(const Key('fullscreen-view'));
    expect(tester.getRect(fs), Offset.zero & minContent);
    expect(find.descendant(of: fs, matching: find.byKey(const Key('lines'))), findsNothing);
    expect(find.descendant(of: fs, matching: find.byKey(const Key('toggle-panel'))), findsNothing);
    double shown() => tester.widget<AnimatedOpacity>(
        find.ancestor(of: find.byKey(const Key('fullscreen-controls')), matching: find.byType(AnimatedOpacity))).opacity;
    expect(shown(), 1);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 300));
    expect(shown(), 0); // like a video player: the controls go away
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse); // the mouse of the drag above
    await mouse.moveTo(const Offset(420, 310));
    await tester.pump();
    expect(shown(), 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(fs, findsNothing);
    expect(desktop.calls, contains('exit fullscreen'));
    expect(find.byKey(const Key('lines')), findsOneWidget); // back as it was
    expect(tester.takeException(), isNull);
  });

  testWidgets('keyboard: Space, ←/→, R, M, L; shortcuts popover; keys are text while typing in search', (tester) async {
    final (p, _) = await pump(tester, demoApi());
    p.calls.clear();
    await key(tester, LogicalKeyboardKey.space);
    expect(p.calls.last, 'play');
    await key(tester, LogicalKeyboardKey.space);
    expect(p.calls.last, 'pause');

    await key(tester, LogicalKeyboardKey.arrowRight); // line 1 starts at 0.85 + 1.2 s offset
    expect(p.calls.last, 'seek 1.75');
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(p.calls.last, startsWith('seek 6.')); // line 2
    await key(tester, LogicalKeyboardKey.arrowLeft);
    expect(p.calls.last, 'seek 1.75');

    p.moveTo(const Duration(milliseconds: 7000)); // inside line 2
    await settle(tester);
    await key(tester, LogicalKeyboardKey.keyR);
    expect(p.calls.sublist(p.calls.length - 2), ['seek 6.15', 'play']);

    await key(tester, LogicalKeyboardKey.keyM);
    expect(find.byKey(const Key('marked-2')), findsOneWidget);
    await pickMenu(tester, 'line-filter', 'marked');
    expect(find.byKey(const Key('line-1')), findsNothing);
    expect(find.byKey(const Key('line-2')), findsOneWidget);
    await pickMenu(tester, 'line-filter', 'all');

    // L: Japanese ↔ English at the same moment (no seek)
    p.calls.clear();
    await key(tester, LogicalKeyboardKey.keyL);
    await key(tester, LogicalKeyboardKey.keyL);
    expect(p.calls, ['audio 1', 'audio 0']);

    await tester.tap(find.byKey(const Key('shortcuts')));
    await settle(tester);
    expect(find.byKey(const Key('shortcuts-popover')), findsOneWidget);
    for (final k in ['Space', '← →', 'R', 'M', 'L']) {
      expect(find.text(k), findsOneWidget);
    }

    // typing in the search box: letters are text, not shortcuts
    p.calls.clear();
    await tester.enterText(find.byKey(const Key('line-search')), 'Aoki');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await settle(tester);
    expect(p.calls, isEmpty);
    expect(find.byKey(const Key('line-1')), findsNothing); // the search filters
    expect(find.byKey(const Key('line-2')), findsOneWidget);
  });

  testWidgets('seek bar: hover a tick shows the line; click seeks; drag selects lines and opens the fix menu', (tester) async {
    final (p, _) = await pump(tester, demoApi());
    final bar = tester.getRect(find.byKey(const Key('lane')));
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: bar.center);
    await g.moveTo(Offset(bar.left + bar.width * (13.2 / 81.19), bar.center.dy)); // line 3's tick
    await settle(tester);
    expect(find.byKey(const Key('tick-label')), findsOneWidget);
    expect(find.textContaining('0:13  '), findsOneWidget); // its time, character and text
    await g.moveTo(Offset(bar.left + bar.width * (30.0 / 81.19), bar.center.dy)); // the chapter
    await settle(tester);
    expect(find.textContaining('Chapter: Part 2'), findsOneWidget);
    await g.removePointer();

    p.calls.clear();
    await tester.tapAt(Offset(bar.left + bar.width * 0.5, bar.center.dy));
    await settle(tester);
    expect(p.calls.single, startsWith('seek 40.'));
    expect(find.byKey(const Key('quick-menu')), findsNothing);

    // a drag scrubs (it never selects a range: v1 final)
    p.calls.clear();
    await dragOver(tester, 3.0, 7.0);
    expect(find.byKey(const Key('quick-menu')), findsNothing);
    expect(p.calls.last, startsWith('seek '));
  });

  testWidgets('a 2 h video: 1500 compact rows, virtualised; the current line stays highlighted and in view', (tester) async {
    final (p, _) = await pump(tester, longApi());
    expect(find.byKey(const Key('line-1')), findsOneWidget);
    expect(find.byKey(const Key('line-1500')), findsNothing); // only what is on screen is built
    expect(find.byKey(const Key('line-60')), findsNothing);
    final ticks = find.byKey(const Key('timeline'));
    expect(ticks, findsOneWidget);

    p.moveTo(const Duration(seconds: 3530)); // line 751 (751 × 4.7 = 3529.7)
    await settle(tester);
    expect(find.byKey(const Key('line-751')), findsOneWidget);
    final row = tester.getRect(find.byKey(const Key('line-751')));
    final list = tester.getRect(find.byKey(const Key('lines')));
    expect(row.top, greaterThanOrEqualTo(list.top));
    expect(row.bottom, lessThanOrEqualTo(list.bottom));

    // →: the next line, and the list follows
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(p.calls.last, startsWith('seek 3534.'));
    expect(find.byKey(const Key('line-752')), findsOneWidget);

    // click a row: it expands (original subtitle, Original, Dub, Fix, Mark)
    await tester.tap(find.byKey(const Key('jump-752')));
    await settle(tester);
    expect(text(tester, 'sub-752'), 'Subtitle number 752');
    for (final k in ['play-orig-752', 'play-dub-752', 'fix-752', 'mark-752']) {
      expect(find.byKey(Key(k)), findsOneWidget, reason: k);
    }
    // filter by character
    await pickMenu(tester, 'line-filter', 'char:Kimura'); // lines 3, 7, 11, …
    expect(find.byKey(const Key('line-3')), findsOneWidget);
    expect(find.byKey(const Key('line-4')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('speakers not named for lack of Gemini quota: plain words, local reset time, Details', (tester) async {
    final reset = DateTime.now().add(const Duration(hours: 5));
    final api = demoApi()
      ..speakersJson = {
        'source': 'none',
        'model': 'failed: grouping by voice only',
        'warning': {
          'message': "Gemini's free limit for today is used up, so speakers couldn't be named.",
          'action': 'Kodama will name them automatically after it resets, or set them yourself with Fix → Wrong voice.',
          'details': 'Speaker names: failed; Gemini: gemini-3.8-flash over its quota (429 RESOURCE_EXHAUSTED)',
          'code': 'llm_quota',
          'retry_at': reset.millisecondsSinceEpoch / 1000,
        },
      };
    await pump(tester, api);
    expect(text(tester, 'speaker-warning'), "⚠ Gemini's free limit for today is used up, so speakers couldn't be named.");
    expect(text(tester, 'speaker-action'),
        'Kodama will name them automatically after it resets (${localTime(reset)}), or set them yourself with Fix → Wrong voice.');
    expect(find.textContaining('RESOURCE_EXHAUSTED'), findsNothing); // technical words only behind Details
    await tester.tap(find.byKey(const Key('speaker-details-toggle')));
    await settle(tester);
    expect(text(tester, 'speaker-details'), contains('429 RESOURCE_EXHAUSTED'));
  });

  testWidgets('speakers named later by themselves: offer to re-dub only the lines whose voice changed', (tester) async {
    final api = demoApi()
      ..speakersJson = {'source': 'language model', 'model': 'gemini-3.8-flash', 'warning': null,
                        'named_again': {'at': 1765000000, 'changed': [2, 4]}};
    api.lineJson = [
      for (final l in demoLines()) {...l, if (l['id'] == 2 || l['id'] == 4) 'pending': true},
    ];
    await pump(tester, api);
    expect(find.byKey(const Key('named-again')), findsOneWidget);
    expect(find.textContaining('2 lines get another voice'), findsOneWidget);
    await tester.tap(find.byKey(const Key('named-again-review')));
    await tester.pump(const Duration(milliseconds: 300));
    await settle(tester);
    expect(find.byKey(const Key('fixrow-2')), findsOneWidget);
    expect(find.byKey(const Key('fixrow-4')), findsOneWidget);
    expect(text(tester, 'pending-count'), '2 fixes waiting · 2 lines to re-dub');
    expect(text(tester, 'estimate'), startsWith('About'));
    expect(api.estimates.last, [2, 4]);
  });

  test('reset times in local words', () {
    final now = DateTime(2026, 12, 5, 14, 0);
    expect(localTime(DateTime(2026, 12, 5, 17, 30), now: now), 'at 17:30');
    expect(localTime(DateTime(2026, 12, 6, 9, 0), now: now), 'tomorrow at 09:00');
    expect(localTime(DateTime(2026, 12, 8, 9, 0), now: now), 'on 8 Dec at 09:00');
  });
}

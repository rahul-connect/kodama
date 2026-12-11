import 'dart:math' as math;

import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/ui/near_tooltip.dart';
import 'package:kodama/core/ui/tick_box.dart';
import 'package:kodama/features/voices/style_sheet.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:kodama/app/router.dart';
import 'package:kodama/core/ui/brand.dart';
import 'package:kodama/features/review/data/dub_player.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'review_helpers.dart' show pickMenu;
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle, text;

/// The add-videos list before Dub: per-video clip and Dub / subtitles, estimates per row and in total, videos that
/// already have English audio, an unsure language, clean titles.
void main() {
  Future<FakeEngineApi> add(WidgetTester tester, Map<String, Map<String, dynamic>> sources,
      {FakeEngineApi? api}) async {
    api ??= FakeEngineApi([]);
    api.sources.addAll(sources);
    await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: sources.keys.toList()));
    await tester.tap(find.byKey(const Key('add-videos')));
    await settle(tester);
    await estimated(tester);
    return api;
  }

  bool ticked(WidgetTester tester, int i) => tester.widget<TickBox>(find.byKey(Key('include-$i'))).value;

  String tip(WidgetTester tester, Finder of) =>
      tester.widget<NearTooltip>(find.ancestor(of: of, matching: find.byType(NearTooltip)).first).message;

  testWidgets('each video has its own clip and Dub / subtitles; "Dub on" stays for the batch', (tester) async {
    final api = await add(tester, {'/v/a.mkv': sourceJson(canSubtitle: true), '/v/b.mkv': sourceJson(canSubtitle: true)});
    expect(find.byKey(const Key('only-clip')), findsNothing); // the batch-level options are gone
    expect(find.byKey(const Key('subs-only')), findsNothing);
    expect(find.byKey(const Key('gpu-choice')), findsOneWidget);
    await pickMenu(tester, 'clip-0', 'clip');
    expect(find.byKey(const Key('clip-start-1')), findsNothing); // only the first row is a clip
    await tester.enterText(find.byKey(const Key('clip-start-0')), '1:45');
    await tester.enterText(find.byKey(const Key('clip-end-0')), '3:45');
    await pickMenu(tester, 'mode-1', 'subs');
    expect(find.byKey(const Key('gpu-choice')), findsOneWidget); // one video is still dubbed
    expect(find.text('Dub 2 videos'), findsOneWidget);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    final creates = api.creates;
    expect(creates, hasLength(2));
    expect(creates[0]['files'], ['/v/a.mkv']);
    expect(creates[0]['options'], allOf(containsPair('start', '1:45'), containsPair('duration', 120.0)));
    expect(creates[0]['options'], isNot(contains('mode')));
    expect(creates[1]['files'], ['/v/b.mkv']);
    expect(creates[1]['options'], containsPair('mode', 'subtitles'));
    expect(creates[1]['options'], isNot(contains('start')));
  });

  testWidgets('only subtitles everywhere: no "Dub on", Make subtitles', (tester) async {
    await add(tester, {'/v/a.mkv': sourceJson(canSubtitle: true)});
    await pickMenu(tester, 'mode-0', 'subs');
    expect(find.byKey(const Key('gpu-choice')), findsNothing);
    expect(find.text('Make subtitles'), findsOneWidget);
  });

  testWidgets('each row shows its estimate, updated when the clip changes; the total is next to Dub',
      (tester) async {
    final api = FakeEngineApi([])..videoSeconds['/v/b.mkv'] = 600;
    await add(tester, {'/v/a.mkv': sourceJson(), '/v/b.mkv': sourceJson(canSubtitle: true)}, api: api);
    expect(text(tester, 'estimate-0'), 'About 10 min GPU · 0.3 Colab units'); // 24 min video
    expect(text(tester, 'estimate-1'), 'About 4 min GPU · 0.1 Colab units');
    expect(text(tester, 'total-estimate'), 'About 14 min GPU · 0.4 Colab units · fits today\'s limit');
    await pickMenu(tester, 'clip-0', 'clip');
    await tester.enterText(find.byKey(const Key('clip-start-0')), '1:00');
    await tester.enterText(find.byKey(const Key('clip-end-0')), '120');
    await estimated(tester);
    expect(api.batchEstimates.last.first.duration, 120.0);
    expect(api.batchEstimates.last.first.start, '1:00');
    expect(text(tester, 'estimate-0'), 'Under 1 min GPU · 0.0 Colab units');
    expect(text(tester, 'total-estimate'), startsWith('About 5 min GPU'));
    await pickMenu(tester, 'mode-1', 'subs');
    await estimated(tester);
    expect(text(tester, 'estimate-1'), 'No GPU needed');
    expect(api.batchEstimates.last.last.subtitlesOnly, isTrue);
  });

  testWidgets('language-model free limits that make it wait: a short note next to the total', (tester) async {
    final api = FakeEngineApi([])
      ..estimateNote = 'Language models: about 30 requests are needed and 12 are left today; some scripts wait until 09:00.';
    await add(tester, {'/v/a.mkv': sourceJson()}, api: api);
    expect(text(tester, 'llm-note'), startsWith('Language models: about 30 requests'));
  });

  testWidgets('a video that already has English audio: asked, unticked until "Dub anyway"', (tester) async {
    final both = sourceJson(summary: 'Dubbing: Japanese (track 2) → English · English subtitles · English (track 1) kept');
    both['audio'] = [
      {'index': 1, 'language': 'en', 'tag': 'eng', 'detected': 'en', 'title': null, 'default': true, 'number': 1},
      {'index': 2, 'language': 'ja', 'tag': 'jpn', 'detected': 'ja', 'title': null, 'default': false, 'number': 2},
    ];
    both['plan']['audio_track'] = 2;
    final api = await add(tester, {'/v/Black Clover 01.mkv': both, '/v/ja.mkv': sourceJson()});
    expect(text(tester, 'english-audio-0'), 'This video already has English audio. Dub anyway?');
    expect(ticked(tester, 0), isFalse);
    expect(ticked(tester, 1), isTrue);
    expect(find.text('Dub'), findsWidgets); // one video so far
    expect(api.batchEstimates.last.map((e) => e.file), ['/v/ja.mkv']); // not in the total yet
    await tester.tap(find.byKey(const Key('dub-anyway-0')));
    await settle(tester);
    await estimated(tester);
    expect(find.byKey(const Key('english-audio-0')), findsNothing);
    expect(ticked(tester, 0), isTrue);
    expect(find.text('Dub 2 videos'), findsOneWidget);
    // ticking the row is the same answer; unticking any row leaves it out
    await tester.tap(find.byKey(const Key('include-1')));
    await settle(tester);
    expect(find.text('Dub 2 videos'), findsNothing);
    await tester.tap(find.byKey(const Key('dub')));
    await settle(tester);
    expect(api.lastCreate!['files'], ['/v/Black Clover 01.mkv']);
  });

  testWidgets('an English-only video behaves the same: ticking the row is "Dub anyway"', (tester) async {
    final en = sourceJson(mode: 'english', summary: 'English audio · no English subtitles', canDub: false,
        reason: 'This video is already spoken in English, so there is nothing to dub.')
      ..['plan']['can_force'] = true;
    final api = await add(tester, {'/v/en.mkv': en});
    api.replans['/v/en.mkv|||true'] = sourceJson(summary: 'Dubbing: English → English · dub anyway');
    expect(ticked(tester, 0), isFalse);
    await tester.tap(find.byKey(const Key('include-0')));
    await settle(tester);
    expect(api.calls, contains('source /v/en.mkv track=null lang=null force=true'));
    expect(ticked(tester, 0), isTrue);
  });

  testWidgets('an unsure language says "probably" and why on hover', (tester) async {
    final unsure = sourceJson(summary: 'Dubbing: Japanese → English')..['plan']['sure'] = false;
    await add(tester, {'/v/a.mkv': unsure});
    final label = find.text('Audio: Japanese (probably)');
    expect(label, findsOneWidget);
    expect(find.textContaining('(?)'), findsNothing);
    expect(tip(tester, label), 'Kodama isn\'t fully sure. Change it here if it\'s wrong.');
  });

  testWidgets('clean titles with the file name on hover', (tester) async {
    const file = '/v/[SubsPlease] Tomb Raider King - S01E12 (1080p) [A1B2C3D4].mkv';
    await add(tester, {file: sourceJson()});
    expect(text(tester, 'staged-title-0'), 'Tomb Raider King · S01E12');
    expect(tip(tester, find.byKey(const Key('staged-title-0'))), '[SubsPlease] Tomb Raider King - S01E12 (1080p) [A1B2C3D4].mkv');
  });

  group('the list is kept in the engine (drafts)', () {
    final containers = <ProviderContainer>[];
    /// The whole app (router: Library ↔ Settings) on [api]; a new call with a new api is a restarted app + engine.
    Future<GoRouter> app(WidgetTester tester, FakeEngineApi api, {List<String> picked = const []}) async {
      final scope = await fakeScope(api: api, desktop: FakeDesktop(picked: picked), prefs: {'setup_done': true});
      final container = ProviderContainer(
          overrides: [...scope, playerFactoryProvider.overrideWithValue(FakePlayer.new)], retry: (_, _) => null);
      containers.add(container);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MacosApp.router(routerConfig: container.read(routerProvider), debugShowCheckedModeBanner: false),
      ));
      await settle(tester);
      return container.read(routerProvider);
    }

    testWidgets('rows and every choice survive Settings and back, and an app + engine restart', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      final both = sourceJson(summary: 'Dubbing: Japanese (track 2) → English · English (track 1) kept');
      both['audio'] = [
        {'index': 1, 'language': 'en', 'tag': 'eng', 'detected': 'en', 'title': null, 'default': true, 'number': 1},
        {'index': 2, 'language': 'ja', 'tag': 'jpn', 'detected': 'ja', 'title': null, 'default': false, 'number': 2},
      ];
      both['plan']['audio_track'] = 2;
      final sources = {
        '/v/a.mkv': sourceJson(canSubtitle: true),
        '/v/b.mkv': sourceJson(canSubtitle: true),
        '/v/Black Clover 01.mkv': both,
      };
      final api = FakeEngineApi([])..sources.addAll(sources);
      final router = await app(tester, api, picked: sources.keys.toList());
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      await pickMenu(tester, 'clip-0', 'clip');
      await tester.enterText(find.byKey(const Key('clip-start-0')), '1:45');
      await tester.enterText(find.byKey(const Key('clip-end-0')), '3:45');
      await pickMenu(tester, 'mode-1', 'subs');
      await tester.tap(find.byKey(const Key('include-1'))); // unticked by the user
      await tester.tap(find.byKey(const Key('dub-anyway-2')));
      await estimated(tester);
      expect(api.draftsJson.map((d) => d['file']), ['/v/a.mkv', '/v/b.mkv', '/v/Black Clover 01.mkv']);
      expect(api.draftsJson[0]['choices']['clip'], {'start': '1:45', 'end': '3:45'});
      expect(api.draftsJson[2]['choices']['dub_anyway'], isTrue);

      void same() {
        expect(text(tester, 'staged-title-0'), 'a');
        expect(find.byKey(const Key('clip-start-0')), findsOneWidget);
        expect(tester.widget<MacosTextField>(find.byKey(const Key('clip-end-0'))).controller!.text, '3:45');
        expect(find.text('Only English subtitles'), findsOneWidget); // row 1
        expect(ticked(tester, 0), isTrue);
        expect(ticked(tester, 1), isFalse);
        expect(ticked(tester, 2), isTrue); // "Dub anyway" kept
        expect(find.byKey(const Key('english-audio-2')), findsNothing);
      }

      router.go('/settings');
      await settle(tester);
      expect(find.byKey(const Key('staged-title-0')), findsNothing);
      router.go('/library');
      await settle(tester);
      await estimated(tester);
      same();

      // quit + restart: a new app and a new engine that read the same job database
      final again = FakeEngineApi([])
        ..sources.addAll(sources)
        ..draftsJson = api.draftsJson;
      await tester.pumpWidget(const SizedBox());
      await app(tester, again);
      await estimated(tester);
      same();
      // dubbed rows leave the list; the unticked one stays
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      await estimated(tester);
      expect(again.draftsJson.map((d) => d['file']), ['/v/b.mkv']);
      // ✕ removes a row for good
      await tester.tap(find.byWidgetPredicate((w) => w is IconBtn && w.tooltip == 'Remove from the list'));
      await settle(tester);
      await estimated(tester);
      expect(again.draftsJson, isEmpty);
      await tester.pump(const Duration(seconds: 2)); // tooltips and the last save settle
      await tester.pumpWidget(const SizedBox());
      for (final c in containers) {
        c.dispose(); // stops the Library's re-read of the running job
      }
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('a moved or deleted file: "File not found" with Remove', (tester) async {
      final api = FakeEngineApi([])
        ..draftsJson = [
          {'file': '/v/gone.mkv', 'choices': {'ticked': true}},
          {'file': '/v/here.mkv', 'choices': {'ticked': true}},
        ]
        ..missingFiles = {'/v/gone.mkv'}
        ..sources['/v/here.mkv'] = sourceJson();
      await pumpQueue(tester, api: api);
      await estimated(tester);
      expect(find.text('File not found. It was moved or deleted.'), findsOneWidget);
      expect(find.byKey(const Key('include-0')), findsNothing);
      expect(api.calls, isNot(contains('source /v/gone.mkv')));
      expect(find.text('Dub'), findsWidgets);
      await tester.tap(find.byKey(const Key('missing-remove-0')));
      await settle(tester);
      await estimated(tester);
      expect(api.draftsJson.map((d) => d['file']), ['/v/here.mkv']);
    });
  });

  group('large batches', () {
    testWidgets('over 10 Colab units: orange total with the share; Dub asks once', (tester) async {
      final api = FakeEngineApi([]);
      final files = {for (var i = 1; i <= 3; i++) '/v/Movie $i.mkv': sourceJson()};
      for (final f in files.keys) {
        api.videoSeconds[f] = 6 * 3600; // 6 h each: 144 GPU min, 4.3 units (the fake's rates)
      }
      await add(tester, files, api: api);
      expect(text(tester, 'total-estimate'), 'About 432 min GPU · 13.0 Colab units · about 13% of this month\'s 100');
      expect(tester.widget<Text>(find.byKey(const Key('total-estimate'))).style!.color, Brand.warningText);
      expect(find.byKey(const Key('clip-hint-0')), findsOneWidget); // over an hour: try a clip
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(text(tester, 'large-question'), 'This uses about 13% of your monthly Colab units. Dub anyway?');
      await tester.tap(find.byKey(const Key('large-cancel')));
      await settle(tester);
      expect(api.lastCreate, isNull);
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('large-dub')));
      await settle(tester);
      expect(api.creates, hasLength(1)); // asked once, then all three in one request
      expect(api.lastCreate!['files'], hasLength(3));
    });

    testWidgets('a clip on a long video: no hint, a normal total, no question', (tester) async {
      final api = FakeEngineApi([])..videoSeconds['/v/Movie.mkv'] = 2 * 3600;
      await add(tester, {'/v/Movie.mkv': sourceJson()}, api: api);
      expect(find.byKey(const Key('clip-hint-0')), findsOneWidget);
      await pickMenu(tester, 'clip-0', 'clip');
      await tester.enterText(find.byKey(const Key('clip-start-0')), '0:00');
      await tester.enterText(find.byKey(const Key('clip-end-0')), '120');
      await estimated(tester);
      expect(find.byKey(const Key('clip-hint-0')), findsNothing);
      expect(tester.widget<Text>(find.byKey(const Key('total-estimate'))).style!.color, isNot(Brand.warningText));
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(find.byKey(const Key('large-question')), findsNothing);
      expect(api.lastCreate, isNotNull);
    });
  });

  testWidgets('"Dub anyway" is a real outline button', (tester) async {
    final en = sourceJson(mode: 'english', summary: 'English audio', canDub: false)..['plan']['can_force'] = true;
    await add(tester, {'/v/en.mkv': en});
    final b = tester.widget<AppButton>(find.byKey(const Key('dub-anyway-0')));
    expect(b.secondary, isTrue);
  });

  test('light warning text passes WCAG AA on the window and card greys; icons keep the system orange', () {
    double lum(Color c) {
      double ch(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
      return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
    }
    double ratio(Color a, Color b) {
      final x = lum(a), y = lum(b);
      return (x > y ? x + 0.05 : y + 0.05) / (x > y ? y + 0.05 : x + 0.05);
    }
    Brand.isDark = false;
    for (final bg in const [Color(0xFFF7F4EF), Color(0xFFECECEC), Color(0xFFF5F5F5), Color(0xFFFFFFFF)]) {
      expect(ratio(Brand.warningText, bg), greaterThanOrEqualTo(4.5), reason: '$bg');
    }
    expect(Brand.warning.toARGB32(), 0xFFFF9500);
  });

  test('translation style: the honorifics example uses a generic name', () {
    expect(honorificChoices['drop'], 'Drop them ("Tanaka")');
    expect(honorificChoices['keep'], 'Keep them ("Tanaka-san")');
    expect(honorificChoices.values.join(), isNot(contains('Ippo')));
  });
}

/// The list asks for its estimate a moment after the last change.
Future<void> estimated(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 400));
  await settle(tester);
}

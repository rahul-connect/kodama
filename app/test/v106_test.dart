// v1.0.6: the Watch & review title (one line over the whole toolbar width, "…" only when it does not fit, the full
// title on hover), no name-based voice UI (the "matching voices" note, its Change…, the "Voice of <name>" dialog),
// clean titles wherever a source video is named.
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:kodama/features/review/data/dub_player.dart';
import 'package:kodama/features/review/presentation/review_screen.dart';
import 'package:kodama/features/voices/presentation/voice_tools.dart';
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, settle;
import 'review_screen_test.dart' show clips, pumpReview;

// ~80 characters once clean: fits a wide window, not the smallest one (the test font is wide)
const long = '/Users/me/Videos/Hajime no Ippo The Fighting S02E04 Episode 4 - The final round.1080p.NF.WEB-DL.AAC2.0.H.264-WADU.mkv';

Future<void> pumpScreen(WidgetTester tester, FakeEngineApi api, Size size) async {
  await tester.binding.setSurfaceSize(size);
  final scope = await fakeScope(api: api);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: [...scope, playerFactoryProvider.overrideWithValue(FakePlayer.new), clipPlayerProvider.overrideWithValue(clips)],
    child: const MacosApp(home: MacosWindow(child: ReviewScreen(jobId: 'j_done')), debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
}

RenderParagraph title(WidgetTester tester) => tester.renderObject<RenderParagraph>(find.byKey(const Key('review-title')));

void main() {
  testWidgets('the title is one line over the full width, "…" only when it does not fit, the full title on hover',
      (tester) async {
    final api = demoApi();
    api.jobs['j_done']!['file'] = long;
    await pumpScreen(tester, api, const Size(1700, 900));
    final wide = title(tester);
    expect(wide.size.width, greaterThan(800)); // not the old fixed 420
    final shownWide = tester.widget<Text>(find.byKey(const Key('review-title'))).data!;
    expect(shownWide, isNot(contains('WEB-DL'))); // the clean title, not the file name
    expect(shownWide, isNot(contains('.mkv')));
    expect(tester.widget<MacosTooltip>(find.ancestor(of: find.byKey(const Key('review-title')),
        matching: find.byType(MacosTooltip)).first).message, shownWide);
    expect(wide.didExceedMaxLines, isFalse);
    // narrower window: the same title, still one line, now with "…"
    await tester.binding.setSurfaceSize(const Size(1000, 680));
    await settle(tester);
    final narrow = title(tester);
    expect(narrow.didExceedMaxLines, isTrue);
    expect(narrow.size.height, lessThan(30)); // one line
    expect(tester.takeException(), isNull);
  });

  testWidgets('no "matching voices" note, no Change…, no voice dialog by a name', (tester) async {
    final api = demoApi()
      ..voicesNoteJson = {
        'message': '3 minor characters had too little speech to copy, so Kodama gave them matching voices.',
        'characters': ['Yagi', 'Referee', 'Announcer'],
      };
    await pumpReview(tester, api);
    expect(find.textContaining('matching voices'), findsNothing);
    expect(find.byKey(const Key('voices-note')), findsNothing);
    expect(find.byKey(const Key('voices-note-change')), findsNothing);
    expect(find.byKey(const Key('voice-choice')), findsNothing);
  });

  test('an episode of a saved voice is named by its clean title', () {
    expect(episodeText('Hajime.no.Ippo.The.Fighting.S02E04.Episode.4.1080p.NF.WEB-DL.AAC2.0.H.264-WADU_0110'),
        allOf(isNot(contains('WEB-DL')), isNot(contains('_0110')), contains('Hajime no Ippo')));
    expect(episodeText('Hajime_no_Ippo_Rising_02'), 'Hajime no Ippo Rising 02');
  });
}

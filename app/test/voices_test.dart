import 'package:aidub_studio/app/window.dart';
import 'package:aidub_studio/features/review/data/dub_player.dart';
import 'package:aidub_studio/features/voices/presentation/voices_screen.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle, text;

Future<FakeClipPlayer> pumpVoices(WidgetTester tester, FakeEngineApi api, {Size size = const Size(1100, 2400)}) async {
  final clips = FakeClipPlayer();
  await tester.binding.setSurfaceSize(size);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: [...await fakeScope(api: api), clipPlayerProvider.overrideWithValue(clips)],
    child: MacosApp(home: MacosWindow(child: VoicesView(scrollController: ScrollController())), debugShowCheckedModeBanner: false),
  ));
  await settle(tester);
  return clips;
}

Future<void> tap(WidgetTester tester, String key) async {
  await tester.ensureVisible(find.byKey(Key(key)));
  await tester.pump();
  await tester.tap(find.byKey(Key(key)));
  await settle(tester);
}

void main() {
  testWidgets('series with size, last use and cleanup date; characters with clips, reference, warning', (tester) async {
    final api = voicesApi();
    final clips = await pumpVoices(tester, api);
    expect(text(tester, 'series-info-s_hajime-no-ippo'), '3 characters · 7 MB · last used 4 Dec 2026');
    expect(text(tester, 'series-when-s_hajime-no-ippo'), startsWith('Deleted on 15 Jan 2027 if no episode'));
    expect(find.text('Also: Hajime no Ippo New Challenger'), findsOneWidget);
    expect(text(tester, 'series-when-s_naruto'), 'No voices saved yet.');

    expect(text(tester, 'voice-info-Takamura'), '18 clips from 1 episode · 39.6 s of clean speech');
    expect(text(tester, 'voice-ref-Takamura'), 'Reference: 9.0 s · good · picked automatically');
    expect(text(tester, 'voice-ref-Ippo'), 'Reference: 4.4 s · usable · picked automatically');
    expect(find.text('Also called Makunouchi'), findsOneWidget);
    expect(text(tester, 'voice-ref-Itagaki'), 'Reference: none yet');
    expect(text(tester, 'voice-warn-Itagaki'), startsWith('⚠ no good voice reference yet: only 1.7 s'));
    expect(find.byKey(const Key('voice-warn-Takamura')), findsNothing);

    await tap(tester, 'sample-Takamura');
    expect(api.played, ['sample Takamura']);
    expect(clips.played, [3]);
    expect(tester.widget<PushButton>(find.byKey(const Key('sample-Itagaki'))).onPressed, isNull); // nothing to play
  });

  testWidgets('rename, merge, use a different reference, back to automatic', (tester) async {
    final api = voicesApi();
    await pumpVoices(tester, api);
    await tap(tester, 'rename-Ippo');
    await tester.enterText(find.byKey(const Key('rename-field')), 'Ippo Makunouchi');
    await tap(tester, 'rename-save');
    expect(api.voicePatches.last, {'rename': {'from': 'Ippo', 'to': 'Ippo Makunouchi'}});
    expect(find.byKey(const Key('voice-Ippo Makunouchi')), findsOneWidget);

    await tap(tester, 'reference-Takamura');
    for (final id in ['c_t1', 'c_t2', 'c_t3', 'c_t4']) {
      expect(find.byKey(Key('cand-$id')), findsOneWidget);
    }
    await tap(tester, 'play-c_t4');
    expect(api.played.last, 'clip c_t4');
    await tap(tester, 'cand-c_t2'); // untick
    await tap(tester, 'cand-c_t3');
    await tap(tester, 'cand-c_t4'); // tick
    expect(find.text('Use 2 clips'), findsOneWidget);
    await tap(tester, 'ref-use');
    expect(api.voicePatches.last, {'reference': {'character': 'Takamura', 'clips': ['c_t1', 'c_t4']}});
    expect(text(tester, 'voice-ref-Takamura'), 'Reference: 5.6 s · usable · picked by you');
    await tap(tester, 'reference-Takamura');
    await tap(tester, 'ref-auto');
    expect(api.voicePatches.last, {'reference': {'character': 'Takamura', 'clips': null}});
    expect(text(tester, 'voice-ref-Takamura'), endsWith('picked automatically'));

    await tap(tester, 'merge-Itagaki');
    await tap(tester, 'merge-go'); // the first other character is preselected
    expect(api.voicePatches.last, {'merge': {'from': 'Itagaki', 'into': 'Takamura'}});
    expect(find.byKey(const Key('voice-Itagaki')), findsNothing);
  });

  testWidgets('keep a series, delete its voices (after confirming), name pronunciations', (tester) async {
    final api = voicesApi();
    await pumpVoices(tester, api);
    await tap(tester, 'keep-s_hajime-no-ippo');
    expect(api.calls, contains('keep s_hajime-no-ippo true'));
    expect(text(tester, 'series-when-s_hajime-no-ippo'), 'Kept: never deleted automatically.');

    await tester.enterText(find.byKey(const Key('say-Aoki')), 'Ah-oh-kee');
    await tap(tester, 'names-save');
    expect(api.calls, contains('series names s_hajime-no-ippo Aoki=Ah-oh-kee'));
    expect(find.text('yours'), findsOneWidget);

    await tap(tester, 'delete-s_hajime-no-ippo');
    await tester.tap(find.byKey(const Key('confirm-delete')));
    await settle(tester);
    expect(api.calls, contains('delete series s_hajime-no-ippo'));
    expect(text(tester, 'voices-note'), 'Deleted 7 MB of voices of Hajime no Ippo.');
    expect(find.byKey(const Key('voice-Takamura')), findsNothing);
  });

  testWidgets('no series yet: a plain explanation', (tester) async {
    await pumpVoices(tester, FakeEngineApi([]));
    expect(find.byKey(const Key('no-series')), findsOneWidget);
  });

  for (final (label, size) in [
    ('minimum', Size(AppWindow.minSize.width - 200, AppWindow.minSize.height - 52)),
    ('wide', const Size(1600, 1000)),
  ]) {
    testWidgets('Voices at the $label window size: every panel open, nothing overflows', (tester) async {
      await pumpVoices(tester, voicesApi(), size: size);
      await tap(tester, 'reference-Takamura');
      await tester.drag(find.byType(ListView).first, const Offset(0, -600));
      await settle(tester);
      expect(find.byKey(const Key('ref-auto')), findsOneWidget);
      await tap(tester, 'merge-Ippo');
      expect(find.byKey(const Key('merge-into')), findsOneWidget);
      await tap(tester, 'rename-Itagaki');
      expect(find.byKey(const Key('rename-field')), findsOneWidget);
    });
  }

  group('adding a video: the series is recognised, and can be confirmed or changed', () {
    testWidgets('recognised from the file name → sent with the job', (tester) async {
      final api = voicesApi(FakeEngineApi([]));
      await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/Hajime_no_Ippo_Rising_02.mkv']));
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      expect(api.calls, contains('guess /v/Hajime_no_Ippo_Rising_02.mkv'));
      expect(text(tester, 'series-0'), 'Series: Hajime no Ippo · recognised from the file name');
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['options'], containsPair('series', 'Hajime no Ippo'));
    });

    testWidgets('changed to a new series', (tester) async {
      final api = voicesApi(FakeEngineApi([]));
      await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/Ippo_Movie.mkv']));
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('series-change-0')));
      await settle(tester);
      expect(find.byKey(const Key('series-pick')), findsOneWidget);
      expect(find.byKey(const Key('series-new')), findsNothing); // a known series is preselected
      await tester.tap(find.byKey(const Key('series-pick')));
      await settle(tester);
      await tester.tap(find.text('New series').last);
      await settle(tester);
      await tester.enterText(find.byKey(const Key('series-new')), 'Ippo Movies');
      await tester.tap(find.byKey(const Key('series-ok')));
      await settle(tester);
      expect(text(tester, 'series-0'), 'Series: Ippo Movies · a new series');
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['options'], containsPair('series', 'Ippo Movies'));
    });

    testWidgets('a new show the AI named', (tester) async {
      final api = voicesApi(FakeEngineApi([]))
        ..guesses['/v/Ashita_no_Joe_01.mkv'] = {
          'series': {'id': 's_ashita-no-joe', 'name': 'Ashita no Joe'}, 'source': 'file name', 'new': true,
          'from_file': 'Ashita no Joe', 'known': [{'id': 's_hajime-no-ippo', 'name': 'Hajime no Ippo'}],
        };
      await pumpQueue(tester, api: api, desktop: FakeDesktop(picked: ['/v/Ashita_no_Joe_01.mkv']));
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      expect(text(tester, 'series-0'), 'Series: Ashita no Joe · a new series');
    });
  });
}

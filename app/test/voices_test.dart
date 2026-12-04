import 'package:aidub_studio/core/ui/app_button.dart';
import 'package:aidub_studio/features/review/data/dub_player.dart';
import 'package:aidub_studio/features/voices/presentation/voice_tools.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:macos_ui/macos_ui.dart';

import 'fakes.dart';
import 'queue_screen_test.dart' show fakeScope, pumpQueue, settle, text;

/// M7a: the voice library has no screen; one character's saved voice is changed from Refine → Wrong voice.
Future<FakeClipPlayer> pumpTools(WidgetTester tester, FakeEngineApi api, String character,
    {Size size = const Size(800, 1600)}) async {
  final clips = FakeClipPlayer();
  await tester.binding.setSurfaceSize(size);
  await tester.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: [...await fakeScope(api: api), clipPlayerProvider.overrideWithValue(clips)],
    child: MacosApp(
      home: MacosWindow(
          child: SingleChildScrollView(child: VoiceTools(seriesId: 's_hajime-no-ippo', character: character))),
      debugShowCheckedModeBanner: false,
    ),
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
  testWidgets('one character: clips, reference, warning, sample', (tester) async {
    final api = voicesApi();
    final clips = await pumpTools(tester, api, 'Takamura');
    expect(text(tester, 'voice-info-Takamura'), '18 clips from 1 episode · 39.6 s of clean speech');
    expect(text(tester, 'voice-ref-Takamura'), 'Reference: 9.0 s · good · picked automatically');
    expect(find.byKey(const Key('voice-Ippo')), findsNothing); // only this character
    await tap(tester, 'sample-Takamura');
    expect(api.played, ['sample Takamura']);
    expect(clips.played, [3]);

    await pumpTools(tester, api, 'Makunouchi'); // found by an alias
    expect(text(tester, 'voice-ref-Ippo'), 'Reference: 4.4 s · usable · picked automatically');
    await pumpTools(tester, api, 'Itagaki');
    expect(text(tester, 'voice-warn-Itagaki'), startsWith('⚠ no good voice reference yet: only 1.7 s'));
    expect(tester.widget<AppButton>(find.byKey(const Key('sample-Itagaki'))).onPressed, isNull);
    await pumpTools(tester, api, 'Nobody');
    expect(find.byKey(const Key('no-saved-voice')), findsOneWidget);
  });

  testWidgets('rename, merge, use a different reference, back to automatic', (tester) async {
    final api = voicesApi();
    await pumpTools(tester, api, 'Takamura');
    await tap(tester, 'reference-Takamura');
    await tap(tester, 'play-c_t4');
    expect(api.played.last, 'clip c_t4');
    await tap(tester, 'cand-c_t2'); // untick
    await tap(tester, 'cand-c_t3');
    await tap(tester, 'cand-c_t4'); // tick
    expect(find.text('Use 2 clips'), findsOneWidget);
    await tap(tester, 'ref-use');
    expect(api.voicePatches.last, {'reference': {'character': 'Takamura', 'clips': ['c_t1', 'c_t4']}});
    expect(text(tester, 'voice-ref-Takamura'), 'Reference: 5.6 s · usable · picked by you');
    expect(text(tester, 'voices-note'), 'Saved. The next dub of this series uses it.');
    await tap(tester, 'reference-Takamura');
    await tap(tester, 'ref-auto');
    expect(api.voicePatches.last, {'reference': {'character': 'Takamura', 'clips': null}});

    await pumpTools(tester, api, 'Ippo');
    await tap(tester, 'rename-Ippo');
    await tester.enterText(find.byKey(const Key('rename-field')), 'Ippo Makunouchi');
    await tap(tester, 'rename-save');
    expect(api.voicePatches.last, {'rename': {'from': 'Ippo', 'to': 'Ippo Makunouchi'}});

    await pumpTools(tester, api, 'Itagaki');
    await tap(tester, 'merge-Itagaki');
    await tap(tester, 'merge-go'); // the first other character is preselected
    expect(api.voicePatches.last, {'merge': {'from': 'Itagaki', 'into': 'Takamura'}});
  });

  testWidgets('at the narrowest form width every panel fits', (tester) async {
    await pumpTools(tester, voicesApi(), 'Takamura', size: const Size(420, 1600));
    await tap(tester, 'reference-Takamura');
    expect(find.byKey(const Key('ref-auto')), findsOneWidget);
    await tap(tester, 'merge-Takamura');
    expect(find.byKey(const Key('merge-into')), findsOneWidget);
    await tap(tester, 'rename-Takamura');
    expect(find.byKey(const Key('rename-field')), findsOneWidget);
  });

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

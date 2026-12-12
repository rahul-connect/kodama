// The README / website screenshots, light and dark, from the real app UI with a fake engine. Only invented data:
// made-up titles and lines, the drawn scenes of docs/media/scenes/ as thumbnails and as the video frame (no film or
// anime frames), no real email, key or path.
//   cd app && KODAMA_SHOTS=../docs/media flutter test integration_test/readme_shots_test.dart -d macos
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:integration_test/integration_test.dart';

import '../test/fakes.dart';
import 'screens_test.dart' show capture, frames, pumpApp;

/// The drawn scenes (docs/media/scenes/make_scenes.py), read from the repo.
Uint8List scene(String name) => File('../docs/media/scenes/$name.png').readAsBytesSync();

/// The player showing a still of "The Lantern Keeper" with the English (AI dub) subtitle of the open line, drawn the
/// way mpv draws subtitles (white, dark outline, bottom centre).
class ScenePlayer extends FakePlayer {
  ScenePlayer(this.frame, this.subtitle);

  final Uint8List frame;
  final String subtitle;

  @override
  Widget view() => ColoredBox(
        key: const Key('video'),
        color: const Color(0xFF000000),
        child: Center(
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: LayoutBuilder(builder: (context, c) {
              final size = c.maxHeight * 0.052;
              TextStyle style(Paint? fg) => TextStyle(
                  fontSize: size, fontWeight: FontWeight.w600, height: 1.25, foreground: fg,
                  color: fg == null ? const Color(0xFFFFFFFF) : null);
              final outline = Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = size * 0.16
                ..color = const Color(0xFF0B0F18);
              return Stack(fit: StackFit.expand, children: [
                Image.memory(frame, fit: BoxFit.cover),
                Positioned(
                  left: c.maxWidth * 0.08,
                  right: c.maxWidth * 0.08,
                  bottom: c.maxHeight * 0.06,
                  child: Stack(children: [
                    Text(subtitle, textAlign: TextAlign.center, style: style(outline)),
                    Text(subtitle, textAlign: TextAlign.center, style: style(null)),
                  ]),
                ),
              ]);
            }),
          ),
        ),
      );
}

FakeEngineApi readmeApi() {
  final api = FakeEngineApi([
    jobJson('j_run', 'dubbing', running: true, file: '/Users/me/Videos/Harbor_Lights_04.mkv',
        eta: {'percent': 58, 'eta_s': 540, 'stage': 'dubbing'}, progress: {'chunk': 2, 'chunks': 3}),
    {
      ...jobJson('j_next', 'waiting_gpu', running: true, file: '/Users/me/Videos/Harbor_Lights_05.mkv'),
      'waiting': true,
      'queue': {'provider': 'colab', 'place': 1, 'label': 'Next on Colab', 'wait_s': 660, 'ready_s': 960},
    },
    jobJson('j_done', 'done', file: '/Users/me/Videos/The_Lantern_Keeper_03.mkv',
        output: '/Users/me/Movies/Kodama/The Lantern Keeper 03 [EN dub].mkv', created: '2026-12-02T10:00:00Z'),
    jobJson('j_short', 'done', file: '/Users/me/Videos/Sunday_Market_short_film.mkv',
        output: '/Users/me/Movies/Kodama/Sunday Market short film [EN dub].mkv', created: '2026-12-01T10:00:00Z'),
  ])
    ..linesSeries = {'id': 's_the-lantern-keeper', 'name': 'The Lantern Keeper'}
    ..charactersJson = ['Mira', 'Tobin', 'Captain Reyes']
    ..nameJson = [
      {'name': 'Tobin', 'say': 'Toh-bin', 'set_by': 'auto', 'lines': [2]},
    ]
    ..mediaJson = {
      ...demoMedia(),
      'file': '/Users/me/Movies/Kodama/The Lantern Keeper 03 [EN dub].mkv',
      'duration_s': 1384.0,
      'chapters': [
        {'title': 'Opening', 'start_s': 0.0, 'end_s': 85.0},
        {'title': 'Part A', 'start_s': 85.0, 'end_s': 690.0},
        {'title': 'Part B', 'start_s': 690.0, 'end_s': 1384.0},
      ],
    }
    ..lineJson = [
      _line(1, 96.2, 99.0, 'The lantern has to stay lit until the ships are home.', 'Mira', 'determined'),
      _line(2, 99.6, 101.4, 'Every ship? Even the old ferry?', 'Tobin', 'surprised',
          checks: ['timing'], suggested: true),
      _line(3, 102.0, 105.1, 'Especially the old ferry. My father sails it tonight.', 'Mira', 'worried'),
      _line(4, 106.3, 108.0, 'Then we keep watch together.', 'Tobin', 'warm'),
      _line(5, 109.5, 112.8, 'Storm on the horizon. Ring the bell twice if you see her lights.', 'Captain Reyes', 'stern'),
      _line(6, 113.4, 114.6, 'Twice. Got it.', 'Tobin', 'nervous'),
      _line(7, 116.0, 119.2, "Look, there! Green and white, that's the ferry!", 'Mira', 'excited'),
      _line(8, 120.1, 122.0, 'She made it.', 'Captain Reyes', 'relieved'),
    ];
  api.thumbs
    ..['j_run'] = scene('harbor-lights')
    ..['j_next'] = scene('harbor-lights')
    ..['j_done'] = scene('lantern-keeper')
    ..['j_short'] = scene('sunday-market');
  return api;
}

Map<String, dynamic> _line(int id, double start, double end, String text, String who, String emotion,
        {List<String> checks = const [], bool suggested = false}) =>
    {
      'id': id, 'start': start, 'end': end, 'sub_text': text, 'dub_text': text, 'character': who,
      'emotion': emotion, 'skip': false, 'flags': checks, 'hints': <String>[], 'warnings': <String>[], 'heard': null,
      'checks': checks,
      if (suggested)
        'suggested_fix': {'kind': 'redub_more_time', 'label': 'Re-dub with more time',
                          'fields': {'new_take': true, 'more_room': true}},
    };

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    testWidgets('README screenshots ($mode)', (tester) async {
      final frame = scene('lantern-keeper');
      final router = await pumpApp(tester, const Size(1280, 800), api: readmeApi(), dark: dark, picked: const [],
          player: () => ScenePlayer(frame, 'Especially the old ferry. My father sails it tonight.'));
      await frames(tester);
      await capture(tester, 'library-$mode');

      router.go('/review/j_done');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('jump-3')));
      await tester.pumpAndSettle();
      await capture(tester, 'review-$mode');

      await tester.tap(find.byKey(const Key('jump-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fix-2')));
      await tester.pumpAndSettle();
      await capture(tester, 'fix-$mode');
    });
  }
}

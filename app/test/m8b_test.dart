import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/ui/near_tooltip.dart';
import 'package:kodama/features/queue/presentation/queue_screen.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;

import 'fakes.dart';
import 'm7d_test.dart' show pumpAt;
import 'queue_screen_test.dart' show fakeScope, settle, text;
import 'review_helpers.dart';
import 'review_screen_test.dart' show pumpReview;

/// M8b small fixes from testing, at 1000×680: moved / deleted dubs, Remove keeps the file, error details,
/// the add-video card (spoken language, audio track, Dub anyway, a Kodama dub dropped again), lines the GPU
/// could not dub, tooltips next to their button.
void main() {
  buttonStates();
  const out = '/Users/me/Movies/Kodama/Ep 1 [EN dub].mkv';

  group('Library: moved and deleted dubs', () {
    testWidgets('in the Trash: "Video deleted" with Remove, no Locate; only a lost one offers Locate file…',
        (tester) async {
      final api = FakeEngineApi([
        jobJson('j_del', 'done', output: out, file: '/v/Ep 1.mkv')
          ..['output_exists'] = false
          ..['output_state'] = 'deleted',
        jobJson('j_lost', 'done', output: out, file: '/v/Ep 2.mkv')
          ..['output_exists'] = false
          ..['output_state'] = 'missing',
      ]);
      await pumpAt(tester, const QueueView(), await fakeScope(api: api));
      expect(find.text('Video deleted'), findsOneWidget);
      expect(find.byKey(const Key('locate-j_del')), findsNothing);
      expect(find.byKey(const Key('remove-j_del')), findsOneWidget);
      expect(find.byKey(const Key('locate-j_lost')), findsOneWidget);
      expect(find.text('File missing'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a dub moved in Finder is found again through its bookmark; one moved to the Trash is "deleted"',
        (tester) async {
      final api = FakeEngineApi([
        jobJson('j_moved', 'done', output: out, file: '/v/Ep 1.mkv')
          ..['output_exists'] = false
          ..['output_state'] = 'missing',
        jobJson('j_trash', 'done', output: '/Users/me/Movies/Kodama/Ep 2.mkv', file: '/v/Ep 2.mkv')
          ..['output_exists'] = false
          ..['output_state'] = 'missing',
        jobJson('j_ok', 'done', output: '/Users/me/Movies/Kodama/Ep 3.mkv', file: '/v/Ep 3.mkv')
          ..['output_exists'] = true
          ..['output_state'] = 'ok',
      ]);
      final marks = FakeBookmarks()
        ..moved['j_moved'] = '/Users/me/Desktop/Ep 1.mkv'
        ..moved['j_trash'] = '/Users/me/.Trash/Ep 2.mkv';
      await pumpAt(tester, const QueueView(), await fakeScope(api: api, bookmarks: marks));
      expect(marks.remembered['j_ok'], '/Users/me/Movies/Kodama/Ep 3.mkv'); // every delivered dub is remembered
      expect(api.calls, contains('locate j_moved /Users/me/Desktop/Ep 1.mkv'));
      expect(find.byKey(const Key('review-j_moved')), findsOneWidget);
      expect(find.byKey(const Key('missing-j_moved')), findsNothing);
      expect(find.text('Video deleted'), findsOneWidget);
      expect(find.byKey(const Key('locate-j_trash')), findsNothing);
    });

    testWidgets('Remove keeps its label; its tooltip says the file stays', (tester) async {
      final api = FakeEngineApi([jobJson('j_ok', 'done', output: out)..['output_exists'] = true]);
      await pumpAt(tester, const QueueView(), await fakeScope(api: api));
      final remove = find.byKey(const Key('remove-j_ok'));
      expect(find.descendant(of: remove, matching: find.text('Remove')), findsOneWidget);
      expect(
          tester.widget<NearTooltip>(find.ancestor(of: remove, matching: find.byType(NearTooltip)).first).message,
          'Remove from Library (the file stays)');
      await tester.tap(remove);
      await settle(tester);
      expect(api.calls, contains('delete j_ok'));
    });

    testWidgets('a failed job: plain words; the technical words only behind Details', (tester) async {
      final api = FakeEngineApi([
        jobJson('j_f', 'failed', error: {
          'code': 'gpu_upload_failed',
          'message': 'The upload to Colab did not finish.',
          'action': 'Press Try again: the parts already uploaded are kept.',
          'details': 'colab upload: HTTP 413 after 3 tries',
        }),
      ]);
      await pumpAt(tester, const QueueView(), await fakeScope(api: api));
      expect(find.text('The upload to Colab did not finish.'), findsOneWidget);
      expect(find.byKey(const Key('error-technical')), findsNothing);
      await tester.tap(find.byKey(const Key('error-details')));
      await settle(tester);
      expect(find.text('colab upload: HTTP 413 after 3 tries'), findsOneWidget);
      expect(find.byKey(const Key('start-j_f')), findsOneWidget); // Try again
    });
  });

  group('the add-video card (1000×680)', () {
    Future<FakeEngineApi> add(WidgetTester tester, Map<String, Map<String, dynamic>> sources,
        {List<Map<String, dynamic>> jobs = const []}) async {
      final api = FakeEngineApi(jobs)..sources.addAll(sources);
      await pumpAt(tester, const QueueView(),
          await fakeScope(api: api, desktop: FakeDesktop(picked: sources.keys.toList())));
      await tester.tap(find.byKey(const Key('add-videos')));
      await settle(tester);
      return api;
    }

    Map<String, dynamic> multi({String lang = 'ja', bool sure = true, int track = 1}) => {
          'file': '/v/multi.mkv', 'duration_s': 1420.0,
          'audio': [
            {'index': 1, 'number': 1, 'language': 'ja', 'default': true, 'sure': true},
            {'index': 2, 'number': 2, 'language': 'ko', 'default': false, 'sure': true},
            {'index': 3, 'number': 3, 'language': 'es', 'default': false, 'sure': true},
          ],
          'subtitles': <Map<String, dynamic>>[],
          'plan': {
            'mode': 'subtitles', 'audio_track': track, 'language': lang, 'sure': sure,
            'summary': 'Dubbing: Japanese (track 1) → English · English subtitles · Other audio kept: Korean, Spanish',
            'other_audio': ['Korean (track 2)', 'Spanish (track 3)'], 'can_dub': true, 'can_subtitle': false,
          },
        };

    testWidgets('several audio tracks: what is dubbed, what is kept; the user picks another track or language',
        (tester) async {
      final api = await add(tester, {'/v/multi.mkv': multi()});
      api.replans['/v/multi.mkv|2||false'] = multi(lang: 'ko', track: 2);
      expect(text(tester, 'source-0'), contains('Dubbing: Japanese (track 1) → English'));
      expect(text(tester, 'source-0'), endsWith('Other audio kept: Korean, Spanish'));
      expect(find.text('Audio: Japanese'), findsOneWidget);
      expect(find.text('Track 1'), findsOneWidget);
      await pickMenu(tester, 'audio-track-0', 2);
      expect(api.calls, contains('source /v/multi.mkv track=2 lang=null force=false'));
      expect(find.text('Audio: Korean'), findsOneWidget);
      await pickMenu(tester, 'audio-language-0', 'th');
      expect(api.calls, contains('source /v/multi.mkv track=2 lang=th force=false'));
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.lastCreate!['options'], containsPair('audio_track', 2));
      expect(api.lastCreate!['options'], containsPair('source_language', 'th'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('unsure language shows "(probably)" and never blocks; Kodama said English → "Dub anyway" wins',
        (tester) async {
      final en = sourceJson(mode: 'english', summary: 'Dubbing: English (track 1) · no English subtitles',
          canDub: false, canSubtitle: true, reason: 'This video is already spoken in English, so there is nothing to dub.')
        ..['plan']['language'] = 'en'
        ..['plan']['can_force'] = true;
      final unsure = sourceJson(summary: 'Dubbing: Japanese (?) → English · English subtitles')
        ..['plan']['sure'] = false;
      final api = await add(tester, {'/v/unsure.mkv': unsure, '/v/en.mkv': en});
      api.replans['/v/en.mkv|||true'] = sourceJson(summary: 'Dubbing: English (track 1) → English · dub anyway')
        ..['plan']['language'] = 'en';
      expect(find.text('Audio: English'), findsOneWidget);
      expect(find.text('Audio: Japanese (probably)'), findsOneWidget);
      expect(find.byKey(const Key('source-block-0')), findsNothing); // unsure: never blocked
      expect(find.descendant(of: find.byKey(const Key('dub')), matching: find.text('Dub')), findsOneWidget); // only the unsure one so far
      await tester.tap(find.byKey(const Key('dub-anyway-1')));
      await settle(tester);
      expect(api.calls, contains('source /v/en.mkv track=null lang=null force=true'));
      expect(find.byKey(const Key('source-block-1')), findsNothing);
      expect(find.text('Dub 2 videos'), findsOneWidget);
      await tester.tap(find.byKey(const Key('dub')));
      await settle(tester);
      expect(api.calls.where((c) => c == 'create'), hasLength(2)); // one per choice
      expect(api.lastCreate!['files'], ['/v/en.mkv']);
      expect(api.lastCreate!['options'], containsPair('dub_anyway', true));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a Kodama dub dropped again reconnects to its job: Watch & review, or Prepare again',
        (tester) async {
      Map<String, dynamic> tagged(String id, bool cache) => sourceJson()
        ..['kodama_job'] = {'id': id, 'known': true, 'cache': cache, 'title': 'Grand Blue · S01E01', 'is_output': false};
      final api = await add(tester, {
        '/Users/me/Desktop/a.mkv': tagged('j_a', true),
        '/Users/me/Desktop/b.mkv': tagged('j_b', false),
      }, jobs: [
        jobJson('j_a', 'done', output: out)..['output_exists'] = false,
        jobJson('j_b', 'done', output: out)..['output_exists'] = false,
      ]);
      expect(api.calls, containsAll(['locate j_a /Users/me/Desktop/a.mkv', 'locate j_b /Users/me/Desktop/b.mkv']));
      expect(text(tester, 'tagged-0'), "This is Kodama's dub of Grand Blue · S01E01 — connected to it again.");
      expect(find.byKey(const Key('tagged-review-0')), findsOneWidget);
      expect(find.byKey(const Key('tagged-cache-1')), findsOneWidget);
      expect(tester.widget<AppButton>(find.byKey(const Key('dub'))).onPressed, isNull); // nothing to dub again
      await tester.tap(find.byKey(const Key('tagged-prepare-1')));
      await settle(tester);
      expect(api.calls, contains('prepare again j_b'));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('Fixes: lines the GPU could not dub keep the original audio and are listed', (tester) async {
    final api = demoApi();
    api.lineJson[1]['failed'] = true;
    api.lineJson[1]['flags'] = ['not_dubbed'];
    await pumpReview(tester, api, size: const Size(1000 - 200, 680 - 52));
    await tab(tester, 'fixes');
    expect(find.byKey(const Key('not-dubbed-head')), findsOneWidget);
    expect(find.byKey(Key('fixrow-failed-${api.lineJson[1]['id']}')), findsOneWidget);
    expect(flagText('not_dubbed'), "Couldn't dub this line");
    expect(tester.takeException(), isNull);
  });

  testWidgets('a player tooltip appears right next to its button', (tester) async {
    await pumpReview(tester, demoApi(), size: const Size(1000 - 200, 680 - 52));
    final btn = find.byKey(const Key('next-line'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(btn));
    await tester.pump();
    await mouse.moveTo(tester.getCenter(btn) + const Offset(1, 0));
    await tester.pump(const Duration(milliseconds: 600));
    final tip = tester.getRect(find.byKey(const Key('near-tooltip')));
    final b = tester.getRect(btn);
    expect((tip.center.dx - b.center.dx).abs(), lessThan(tip.width / 2 + 1)); // over the button, not off to a side
    expect((tip.bottom - b.top).abs(), lessThan(10)); // just above it
    await mouse.removePointer();
  });
}

/// M8b follow-up: buttons by state (a running or waiting job never shows Start).
void buttonStates() {
  testWidgets('Start only for a queued job not started; running / waiting: Pause + Cancel; failed: Try again',
      (tester) async {
    final api = FakeEngineApi([
      jobJson('j_q', 'queued', file: '/v/a.mkv'),
      jobJson('j_run', 'dubbing', running: true, file: '/v/b.mkv'),
      jobJson('j_wait', 'waiting_gpu', file: '/v/c.mkv'),
      jobJson('j_attach', 'dubbing', file: '/v/d.mkv', progress: {'remote': {'provider': 'kaggle'}}),
      jobJson('j_p', 'paused', file: '/v/e.mkv'),
      jobJson('j_f', 'failed', file: '/v/f.mkv',
          error: {'code': 'results_missing', 'message': 'The GPU results of this job are no longer on this computer.',
                  'action': 'Press Try again: the dub is made again (parts already finished on the GPU are kept).'}),
      jobJson('j_part', 'partial', file: '/v/g.mkv', output: '/o/g.mkv')..['output_exists'] = true,
    ]);
    await pumpAt(tester, const QueueView(), await fakeScope(api: api), size: const Size(1000, 2600)); // all tiles
    String? start(String id) {
      final f = find.byKey(Key('start-$id'));
      if (f.evaluate().isEmpty) return null;
      return tester.widget<Text>(find.descendant(of: f, matching: find.byType(Text))).data;
    }

    expect(start('j_q'), 'Start');
    for (final id in ['j_run', 'j_wait', 'j_attach']) {
      expect(start(id), isNull, reason: id);
      expect(find.byKey(Key('pause-$id')), findsOneWidget, reason: id);
      expect(find.byKey(Key('cancel-$id')), findsOneWidget, reason: id);
    }
    expect(start('j_p'), isNull);
    expect(find.byKey(const Key('resume-j_p')), findsOneWidget);
    expect(start('j_f'), 'Try again');
    expect(start('j_part'), 'Dub the rest');
    // no unfinished sentence ("Import them again:.")
    expect(find.textContaining(':.'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

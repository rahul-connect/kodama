// The review screen on the real engine and the real player (media_kit / mpv), with a finished dub from
// the job store. Read-only: it plays, switches tracks, plays one line alone and asks for a re-dub
// estimate, then discards the fix. No GPU, nothing is re-dubbed.
//   cd app && flutter test integration_test/review_real_test.dart -d macos
// Screenshots go to build/screens/real_*.png.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:aidub_studio/app/router.dart';
import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/core/engine/engine_providers.dart';
import 'package:aidub_studio/core/prefs/app_prefs.dart';
import 'package:aidub_studio/features/queue/application/queue_controller.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:integration_test/integration_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _shot = GlobalKey();

Future<void> waitFor(WidgetTester t, bool Function() ok, Duration max, {String what = ''}) async {
  final end = DateTime.now().add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
    await t.pump();
  }
}

Future<void> shot(WidgetTester t, String name) async {
  await t.pump();
  Directory('build/screens').createSync(recursive: true);
  await t.runAsync(() async {
    final b = _shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: 1);
    final rec = ui.PictureRecorder();
    Canvas(rec)
      ..drawRect(Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), Paint()..color = const Color(0xFFF6F6F6))
      ..drawImage(img, Offset.zero, Paint());
    final png = await (await rec.endRecording().toImage(img.width, img.height)).toByteData(format: ui.ImageByteFormat.png);
    File('build/screens/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
  });
}

String timeText(WidgetTester t) => t.widget<Text>(find.byKey(const Key('time'))).data!;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('review a finished dub with the real engine and player', (t) async {
    await const MacosWindowUtilsConfig().apply();
    MediaKit.ensureInitialized();
    final sp = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [sharedPrefsProvider.overrideWithValue(sp)]);
    final sup = c.read(engineSupervisorProvider);
    final adopted = File('${Platform.environment['HOME']}/Library/Application Support/AIDubStudio/engine.json').existsSync();
    sup.start();
    t.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1;
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: RepaintBoundary(
        key: _shot,
        child: MacosApp.router(routerConfig: c.read(routerProvider), debugShowCheckedModeBanner: false),
      ),
    ));
    await waitFor(t, () => sup.current.isRunning, const Duration(minutes: 2), what: 'the engine');
    await waitFor(t, () => c.read(queueProvider).connected && c.read(queueProvider).jobs.isNotEmpty,
        const Duration(seconds: 30), what: 'the job list');
    final done = c
        .read(queueProvider)
        .jobs
        .map((v) => v.job)
        .where((j) => j.state == JobState.done && j.output != null && File(j.output!).existsSync())
        .toList();
    expect(done, isNotEmpty, reason: 'no finished dub in the job store');
    final id = done.first.id;
    debugPrint('REVIEW job $id ${done.first.output}');

    c.read(routerProvider).go('/review/$id');
    await waitFor(t, () => find.byKey(const Key('lines')).evaluate().isNotEmpty, const Duration(seconds: 30), what: 'lines');
    await waitFor(t, () => find.byKey(const Key('time')).evaluate().isNotEmpty, const Duration(seconds: 10), what: 'player');
    final dur = timeText(t).split(' / ').last;
    debugPrint('REVIEW time ${timeText(t)}');
    expect(dur, isNot('0:00'));

    // play: the position moves
    await t.tap(find.byKey(const Key('play')));
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 3)));
    await t.pump();
    debugPrint('REVIEW playing ${timeText(t)}');
    expect(timeText(t), isNot(startsWith('0:00 ')));
    await shot(t, 'real_review_playing');
    await t.tap(find.byKey(const Key('play')));
    await t.pump();

    // Japanese audio, then a line alone with the dub; it stops by itself after the line
    await t.tap(find.byKey(const Key('audio')));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text('Japanese').last);
    await t.pump(const Duration(milliseconds: 300));
    final firstDub = find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('play-dub-'));
    await t.tap(firstDub.first);
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 7)));
    await t.pump();
    final after = timeText(t);
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await t.pump();
    debugPrint('REVIEW line alone stopped at $after / ${timeText(t)}');
    expect(timeText(t), after, reason: 'the player should have paused at the end of the line');

    // a fix shows the engine's real estimate; discarded, never applied
    final fix = find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('fix-'));
    await t.tap(fix.first);
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith('fixmenu-') && (w.key! as ValueKey<String>).value.endsWith('-edit')));
    await t.pump(const Duration(milliseconds: 300));
    await t.enterText(find.byKey(const Key('edit-text')), 'A test fix that is never applied.');
    await t.tap(find.byKey(const Key('edit-save')));
    await waitFor(t, () => find.textContaining('About ').evaluate().isNotEmpty, const Duration(seconds: 20), what: 'estimate');
    debugPrint('REVIEW estimate ${t.widget<Text>(find.byKey(const Key('estimate'))).data}');
    await shot(t, 'real_review_fix');
    await t.tap(find.byKey(const Key('discard')));
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('apply-bar')), findsNothing);

    await t.pumpWidget(const SizedBox());
    if (!adopted) await sup.stop();
    c.dispose();
  }, timeout: const Timeout(Duration(minutes: 6)));
}

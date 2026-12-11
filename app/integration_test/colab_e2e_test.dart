// End to end on a real engine and a real Colab GPU (costs ~0.2 compute units, ~15 min):
//   cd app && KODAMA_E2E_VIDEO=/path/to/video.mkv flutter test integration_test/colab_e2e_test.dart -d macos
// The app starts the engine, hands over keys, and the test drives the Library screen like a user:
// add the video (the open panel is the only stub), "Only a clip" 13:30 + 80 s, GPU Colab, Dub,
// then waits for live progress to reach Done and checks the MKV exists. Quitting stops the engine.
import 'dart:io';

import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/engine/engine_providers.dart';
import 'package:kodama/core/platform/desktop.dart';
import 'package:kodama/core/prefs/app_prefs.dart';
import 'package:kodama/features/queue/application/queue_controller.dart';
import 'package:kodama/features/settings/application/key_handover.dart';
import 'package:kodama/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:integration_test/integration_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class PickedDesktop extends Desktop {
  const PickedDesktop(this.video);
  final String video;
  @override
  Future<List<String>> pickVideos() async => [video];
}

Future<void> waitFor(WidgetTester t, bool Function() ok, Duration max, {String what = ''}) async {
  final end = DateTime.now().add(max);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(seconds: 2));
    await t.pump();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // the 1330 test clip in the repo's input/ (run from app/), or --dart-define=KODAMA_E2E_VIDEO=<path>
  const given = String.fromEnvironment('KODAMA_E2E_VIDEO');
  final video = given.isNotEmpty ? given : p.join(Directory.current.parent.path, 'input', 'Hajime_no_Ippo_sample.mkv');

  testWidgets('dub the 1330 clip from the app on Colab', (t) async {
    expect(File(video).existsSync(), isTrue, reason: 'no test video at $video');
    await const MacosWindowUtilsConfig().apply();
    final sp = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(sp),
      desktopProvider.overrideWithValue(PickedDesktop(video)),
    ]);
    await c.read(prefsProvider.notifier).setGpu('colab');
    final sup = c.read(engineSupervisorProvider);
    sup.start();
    c.listen(keyHandoverProvider, (_, _) {});
    await t.pumpWidget(UncontrolledProviderScope(container: c, child: const KodamaApp()));

    await waitFor(t, () => sup.current.isRunning, const Duration(minutes: 3), what: 'the engine');
    await waitFor(t, () => c.read(keyHandoverProvider).hasValue, const Duration(seconds: 30), what: 'keys');
    final keys = c.read(keyHandoverProvider).value!;
    expect(keys['gemini'], isNotNull, reason: 'Gemini key missing (Keychain or .env)');
    await waitFor(t, () => c.read(queueProvider).connected, const Duration(seconds: 30), what: 'queue');
    final before = c.read(queueProvider).jobs.map((v) => v.job.id).toSet();

    await t.tap(find.byKey(const Key('add-videos')));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.descendant(of: find.byKey(const Key('clip-0')), matching: find.byType(MacosPulldownButton)));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(const ValueKey('menu-item-clip')).last);
    await t.pump(const Duration(milliseconds: 300));
    await t.enterText(find.byKey(const Key('clip-start-0')), '13:30');
    await t.enterText(find.byKey(const Key('clip-end-0')), '80');
    await t.tap(find.byKey(const Key('dub')));
    await waitFor(t, () => c.read(queueProvider).jobs.any((v) => !before.contains(v.job.id)),
        const Duration(minutes: 2), what: 'the new job');
    final id = c.read(queueProvider).jobs.firstWhere((v) => !before.contains(v.job.id)).job.id;
    debugPrint('E2E job $id');

    final seen = <String>{};
    final start = DateTime.now();
    JobView v() => c.read(queueProvider).jobs.firstWhere((x) => x.job.id == id);
    await waitFor(t, () {
      final j = v();
      final line = '${j.job.state.name} ${j.live?.stage ?? ''} ${j.chunk ?? ''}/${j.chunks ?? ''} ${j.live?.message ?? ''}';
      if (seen.add(line)) debugPrint('E2E +${DateTime.now().difference(start).inSeconds}s $line');
      return const {JobState.done, JobState.failed, JobState.partial, JobState.paused}.contains(j.job.state) &&
          !j.job.running;
    }, const Duration(minutes: 45), what: 'the dub');

    final j = v().job;
    expect(j.state, JobState.done, reason: '${j.error?.message} → ${j.error?.action}');
    expect(File(j.output!).existsSync(), isTrue);
    await t.pump();
    expect(find.byKey(Key('finder-$id')), findsOneWidget);
    expect(find.text('Done'), findsWidgets);
    debugPrint('E2E output ${j.output}');

    await sup.stop();
    expect(File('${Platform.environment['HOME']}/Library/Application Support/Kodama/engine.json').existsSync(),
        isFalse);
  }, timeout: const Timeout(Duration(minutes: 55)));
}

// The silent demo walkthrough (README + website), recorded from the real app UI with a fake engine and the same
// invented data and drawn scenes as the screenshots: add a video → Dub → progress → Watch & review (lines follow
// playback) → Fix a line → Apply. Light theme, 1280 × 800, 30 fps. Frames are piped to ffmpeg (a near-lossless
// master); app/tool/make_demo.sh then makes docs/media/demo.mp4 and demo.gif.
//   cd app && KODAMA_DEMO=../docs/media/demo-master.mp4 flutter test integration_test/walkthrough_test.dart -d macos
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show timeDilation;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:integration_test/integration_test.dart';

import '../test/fakes.dart';
import 'readme_shots_test.dart' show readmeApi, scene;
import 'screens_test.dart' show pumpApp, shotKey;

const fps = 30;
const size = Size(1280, 800);
const file = '/Users/me/Videos/The_Lantern_Keeper_03.mkv';

/// The player: the Lantern Keeper still with the English (AI dub) subtitle of whatever line is playing.
class WalkPlayer extends FakePlayer {
  WalkPlayer(this.frame, this.lines);

  final Uint8List frame;
  final List<(double, double, String)> lines;

  String _subtitle(Duration at) {
    final s = at.inMilliseconds / 1000;
    for (final (a, b, t) in lines) {
      if (s >= a && s <= b) return t;
    }
    return '';
  }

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
                Image.memory(frame, fit: BoxFit.cover, gaplessPlayback: true),
                Positioned(
                  left: c.maxWidth * 0.08,
                  right: c.maxWidth * 0.08,
                  bottom: c.maxHeight * 0.06,
                  child: StreamBuilder<Duration>(
                    stream: position,
                    initialData: positionNow,
                    builder: (context, snap) {
                      final t = _subtitle(snap.data ?? Duration.zero);
                      return Stack(children: [
                        Text(t, textAlign: TextAlign.center, style: style(outline)),
                        Text(t, textAlign: TextAlign.center, style: style(null)),
                      ]);
                    },
                  ),
                ),
              ]);
            }),
          ),
        ),
      );
}

/// Grabs every frame (with a drawn mouse pointer) into ffmpeg; moves a real mouse so hovers and clicks happen.
class Recorder {
  Recorder(this.tester, this.ffmpeg);

  final WidgetTester tester;
  final Process ffmpeg;
  late TestGesture mouse;
  Offset at = const Offset(1000, 560);
  bool pressed = false;
  int frames = 0;

  /// Called every frame before it is drawn (playback, progress).
  void Function()? onFrame;

  Future<void> start() async {
    mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: at);
  }

  Future<void> frame() async {
    onFrame?.call();
    await tester.pump();
    await tester.runAsync(() async {
      final b = shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final img = await b.toImage(pixelRatio: 1);
      final rec = ui.PictureRecorder();
      final c = Canvas(rec)
        ..drawRect(Offset.zero & size, Paint()..color = const Color(0xFFF6F6F6))
        ..drawImage(img, Offset.zero, Paint());
      _pointer(c);
      final out = await rec.endRecording().toImage(size.width.toInt(), size.height.toInt());
      final raw = await out.toByteData(format: ui.ImageByteFormat.rawRgba);
      ffmpeg.stdin.add(raw!.buffer.asUint8List());
      await ffmpeg.stdin.flush();
    });
    frames++;
  }

  void _pointer(Canvas c) {
    if (pressed) {
      c.drawCircle(at, 15, Paint()..color = const Color(0x33E5482D));
    }
    final p = Path()
      ..moveTo(0, 0)
      ..lineTo(0, 18)
      ..lineTo(4.5, 14)
      ..lineTo(7.5, 21)
      ..lineTo(10.5, 19.8)
      ..lineTo(7.5, 13)
      ..lineTo(13, 13)
      ..close();
    final s = p.shift(at);
    c
      ..drawPath(s.shift(const Offset(0, 1)), Paint()..color = const Color(0x33000000))
      ..drawPath(s, Paint()..color = const Color(0xFF141A28))
      ..drawPath(
          s,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.4
            ..strokeJoin = StrokeJoin.round
            ..color = const Color(0xFFFFFFFF));
  }

  Future<void> hold(double seconds) async {
    for (var i = 0; i < (seconds * fps).round(); i++) {
      await frame();
    }
  }

  Future<void> moveTo(Offset target, {double seconds = 0.45}) async {
    final from = at, n = math.max(1, (seconds * fps).round());
    for (var i = 1; i <= n; i++) {
      final t = i / n, e = t < 0.5 ? 4 * t * t * t : 1 - math.pow(-2 * t + 2, 3) / 2; // ease in-out
      at = Offset.lerp(from, target, e.toDouble())!;
      await mouse.moveTo(at);
      await frame();
    }
  }

  Future<void> click(Finder f, {double seconds = 0.55, Offset nudge = Offset.zero}) async {
    await moveTo(tester.getCenter(f) + nudge, seconds: seconds);
    pressed = true;
    await mouse.down(at);
    await frame();
    await frame();
    await mouse.up();
    pressed = false;
    await frame();
  }

  /// Types into the focused field, a character every other frame.
  Future<void> type(Finder f, String from, String to) async {
    var common = 0;
    while (common < from.length && common < to.length && from[common] == to[common]) {
      common++;
    }
    for (var n = from.length; n > common; n -= 2) {
      await tester.enterText(f, from.substring(0, math.max(common, n - 2)));
      await frame();
    }
    for (var n = common + 1; n <= to.length; n++) {
      await tester.enterText(f, to.substring(0, n));
      if (n.isEven) await frame();
    }
    await frame();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('demo walkthrough', (tester) async {
    final out = Platform.environment['KODAMA_DEMO'] ?? 'build/demo-master.mp4';
    final api = readmeApi();
    // the Library before: two finished dubs
    api.jobs
      ..remove('j_run')
      ..remove('j_next')
      ..remove('j_done');
    api.jobs['j_harbor'] = jobJson('j_harbor', 'done', file: '/Users/me/Videos/Harbor_Lights_04.mkv',
        output: '/Users/me/Movies/Kodama/Harbor Lights 04 [EN dub].mkv', created: '2026-12-02T10:00:00Z');
    api.thumbs
      ..['j_harbor'] = scene('harbor-lights')
      ..['j_new0'] = scene('lantern-keeper');
    api.guesses[file] = {
      'series': {'id': 's_the-lantern-keeper', 'name': 'The Lantern Keeper'},
      'source': 'known', 'new': false, 'from_file': 'The Lantern Keeper',
      'known': [{'id': 's_the-lantern-keeper', 'name': 'The Lantern Keeper'}],
    };
    final lines = [
      for (final l in api.lineJson)
        ((l['start'] as num).toDouble(), (l['end'] as num).toDouble(), l['dub_text'] as String),
    ];
    final frame = scene('lantern-keeper');
    late WalkPlayer player;
    final events = FakeEvents();

    await pumpApp(tester, size, api: api, picked: const [file], player: () => player = WalkPlayer(frame, lines), events: events);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    final ffmpeg = await tester.runAsync(() => Process.start('ffmpeg', [
          '-y', '-loglevel', 'error', '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', '1280x800', '-r', '$fps', '-i', '-',
          '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '10', '-pix_fmt', 'yuv444p', out, //
        ], environment: {'PATH': '/opt/homebrew/bin:/usr/local/bin:${Platform.environment['PATH']}'}));
    final rec = Recorder(tester, ffmpeg!);
    await rec.start();

    // Animations run on the real clock while a frame takes longer to grab than 1/30 s: slow them to match.
    final sw = Stopwatch()..start();
    await rec.hold(0.5);
    timeDilation = math.max(1.0, sw.elapsedMilliseconds / rec.frames / (1000 / fps));

    // 1. add a video, Dub
    await rec.click(find.byKey(const Key('add-videos')), seconds: 0.45);
    await rec.hold(1.0);
    await rec.click(find.byKey(const Key('dub')), seconds: 0.45);
    await rec.hold(0.3);

    // 2. progress: preparing → dubbing (3 parts) → assembling → done
    final job = api.jobs['j_new0']!;
    var step = 0;
    const plan = [
      ('preparing', 4, 900), ('preparing', 9, 840), ('preparing', 14, 780), ('dubbing', 20, 700), ('dubbing', 28, 610),
      ('dubbing', 37, 520), ('dubbing', 46, 430), ('dubbing', 55, 350), ('dubbing', 64, 270), ('dubbing', 73, 200),
      ('dubbing', 81, 140), ('assembling', 88, 80), ('assembling', 94, 40), ('evaluating', 98, 10),
    ];
    for (final (state, percent, left) in plan) {
      job
        ..['state'] = state
        ..['running'] = true
        ..['eta'] = {'percent': percent, 'eta_s': left, 'stage': state};
      if (state == 'dubbing') job['progress'] = {'chunk': (percent - 20) ~/ 21, 'chunks': 3};
      events.emit({'type': 'state', 'job': 'j_new0', 'state': state});
      await rec.hold(0.2);
      step++;
    }
    job
      ..['state'] = 'done'
      ..['running'] = false
      ..['eta'] = null
      ..['output'] = '/Users/me/Movies/Kodama/The Lantern Keeper 03 [EN dub].mkv';
    events.emit({'type': 'finished', 'job': 'j_new0', 'output': job['output'], 'partial': false});
    events.emit({'type': 'state', 'job': 'j_new0', 'state': 'done'});
    await rec.hold(0.7);

    // 3. Watch & review: play from line 2, the list and the subtitle follow
    await rec.click(find.byKey(const Key('review-j_new0')), seconds: 0.45);
    await rec.hold(0.3);
    await rec.click(find.byKey(const Key('jump-2')), seconds: 0.45);
    await rec.hold(0.2);
    await rec.click(find.byKey(const Key('play')), seconds: 0.45);
    rec.onFrame = () {
      if (player.isPlaying) player.moveTo(player.positionNow + const Duration(milliseconds: 1000 ~/ fps));
    };
    await rec.moveTo(const Offset(560, 420), seconds: 0.45);
    await rec.hold(2.2);
    await rec.click(find.byKey(const Key('play')), seconds: 0.45);
    rec.onFrame = null;

    // 4. Fix line 3: new words, Add fix
    await rec.click(find.byKey(const Key('jump-3')), seconds: 0.45);
    await rec.hold(0.2);
    await rec.click(find.byKey(const Key('fix-3')), seconds: 0.45);
    await rec.hold(0.3);
    await rec.click(find.byKey(const Key('fixmenu-3-edit')), seconds: 0.45);
    await rec.hold(0.2);
    final field = find.byKey(const Key('edit-text'));
    await rec.click(field, seconds: 0.4);
    await rec.type(field, 'Especially the old ferry. My father sails it tonight.',
        'Especially the old ferry. Father takes it out tonight.');
    await rec.hold(0.2);
    await rec.click(find.byKey(const Key('edit-save')), seconds: 0.45);
    await rec.hold(0.3);

    // 5. Fixes → Apply: only that line is made again
    await rec.click(find.byKey(const Key('tab-fixes')), seconds: 0.45);
    await rec.hold(0.5);
    await rec.click(find.byKey(const Key('apply')), seconds: 0.45);
    await rec.hold(1.5);

    await tester.runAsync(() async {
      await ffmpeg.stdin.close();
      final err = await ffmpeg.stderr.transform(const SystemEncoding().decoder).join();
      expect(await ffmpeg.exitCode, 0, reason: err);
    });
    // ignore: avoid_print
    print('walkthrough: ${rec.frames} frames (${(rec.frames / fps).toStringAsFixed(1)} s), $step progress steps, '
        'dilation ${timeDilation.toStringAsFixed(2)} → $out');
    timeDilation = 1.0;
  });
}

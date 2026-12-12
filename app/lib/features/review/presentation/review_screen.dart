import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/ui/brand.dart';
import '../../../core/api/models.dart';
import '../../../core/platform/desktop.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/app_button.dart';
import '../../queue/application/queue_controller.dart';
import '../../queue/presentation/job_tile.dart' show timeLeft;
import '../../shell/choice_banner.dart';
import '../application/marks.dart';
import '../application/review_controller.dart';
import '../data/dub_player.dart';
import 'player_panel.dart';
import 'quick_fix.dart';
import 'ask_kodama.dart';
import 'review_panel.dart';

/// Watch a finished or partial dub and fix lines (PRODUCT_SPEC §5.4, §5.5).
class ReviewScreen extends ConsumerWidget {
  const ReviewScreen({super.key, required this.jobId});

  final String jobId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final job = ref.watch(queueProvider.select((q) => q.jobs.where((v) => v.job.id == jobId).firstOrNull?.job));
    return MacosScaffold(
      toolBar: ToolBar(
        // v1.0.6: one line over all the width the toolbar has (the toolbar clamps this to it), "…" only when it does
        // not fit, the full title on hover
        title: MacosTooltip(
          message: job?.title ?? 'Review',
          child: Text(job?.title ?? 'Review',
              key: const Key('review-title'), maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
        ),
        titleWidth: 10000,
        leading: Align(
          alignment: Alignment.centerLeft,
          widthFactor: 1,
          child: IconBtn(
            key: const Key('back'),
            icon: CupertinoIcons.chevron_left,
            tooltip: 'Back to the library',
            onPressed: () => context.go('/library'),
          ),
        ),
      ),
      children: [ContentArea(builder: (context, _) => ReviewView(jobId: jobId))],
    );
  }
}

class ReviewView extends ConsumerStatefulWidget {
  const ReviewView({super.key, required this.jobId});

  final String jobId;

  /// Side by side from this width (the smallest window is wider); below it the video is above the lines.
  static const sideBySide = 700.0;

  /// The side panel's width limits (it is resizable by dragging its edge).
  static const minPanel = 280.0, maxPanelShare = 0.6;

  @override
  ConsumerState<ReviewView> createState() => _ReviewViewState();
}

class _ReviewViewState extends ConsumerState<ReviewView> {
  late final DubPlayer _player = ref.read(playerFactoryProvider)();
  MediaInfo? _opened;
  int _audio = 0;
  int? _subs;
  int? _current;
  StreamSubscription<Duration>? _pos, _lineStop;

  /// Picked on the timeline's lines lane, and the quick fix chosen for it (while its form is open).
  LaneSelection? _sel;
  String? _kind;

  /// "Describe the problem" is open with this text to start from.
  AskPrefill? _ask;

  /// The side panel: shown, and its width once the user has dragged its edge.
  bool _panel = true;
  double? _panelW;
  bool _fullScreen = false;
  final _focus = FocusNode(debugLabel: 'review');

  @override
  void initState() {
    super.initState();
    _pos = _player.position.listen(_follow);
  }

  @override
  void dispose() {
    _fsEntry?.remove();
    _fsEntry = null;
    _pos?.cancel();
    _lineStop?.cancel();
    _noteTimer?.cancel();
    _focus.dispose();
    unawaited(_player.dispose());
    super.dispose();
  }

  /// (Re)open the video whenever the engine gives a new media answer (first load, after a re-dub).
  void _open(MediaInfo m) {
    if (identical(m, _opened)) return;
    _opened = m;
    _audio = m.audio.where((a) => a.isDefault).firstOrNull?.index ?? 0;
    _subs = m.subtitles.where((s) => s.isDefault).firstOrNull?.index;
    final at = _player.positionNow;
    unawaited(() async {
      await _player.open(m.file);
      await _player.setAudio(_audio);
      await _player.setSubtitles(_subs);
      if (at > Duration.zero) await _player.seek(at);
    }());
  }

  void _follow(Duration p) {
    final s = ref.read(reviewProvider(widget.jobId)).value;
    if (s == null || s.media == null) return;
    final t = p.inMilliseconds / 1000 - s.media!.lineOffsetS;
    final cur = s.lines.lines.where((l) => t >= l.start - 0.05 && t <= l.end + 0.05).firstOrNull?.id;
    if (cur != _current && mounted) setState(() => _current = cur);
  }

  Duration _at(double lineTime, MediaInfo m) =>
      Duration(milliseconds: ((lineTime + m.lineOffsetS) * 1000).round().clamp(0, 1 << 31));

  Future<void> _jump(ReviewLine l) async {
    final m = ref.read(reviewProvider(widget.jobId)).value?.media;
    if (m == null) return;
    await _player.seek(_at(l.start - 0.3, m));
  }

  /// Play only this line, with the original voices or the dub, then go back to the track that was on.
  Future<void> _playLine(ReviewLine l, {required bool original}) async {
    final m = ref.read(reviewProvider(widget.jobId)).value?.media;
    if (m == null) return;
    final track = original ? m.originalAudio : m.dubAudio;
    final before = _audio;
    await _lineStop?.cancel();
    if (track != null) await _player.setAudio(track.index);
    await _player.seek(_at(l.start - 0.15, m));
    await _player.play();
    final end = _at(l.end + 0.25, m);
    _lineStop = _player.position.listen((p) async {
      if (p < end) return;
      final sub = _lineStop;
      _lineStop = null;
      unawaited(sub?.cancel()); // not awaited: cancelling inside its own callback
      await _player.pause();
      if (track != null && track.index != before) await _player.setAudio(before);
    });
  }

  double get _nowLineTime {
    final m = ref.read(reviewProvider(widget.jobId)).value?.media;
    return _player.positionNow.inMilliseconds / 1000 - (m?.lineOffsetS ?? 0);
  }

  /// The line playing now, else the nearest one.
  ReviewLine? _lineNow() {
    final s = ref.read(reviewProvider(widget.jobId)).value;
    if (s == null) return null;
    final ls = s.lines.lines;
    if (_current != null) return ls.where((l) => l.id == _current).firstOrNull;
    if (ls.isEmpty) return null;
    final t = _nowLineTime;
    double gap(ReviewLine l) => t < l.start ? l.start - t : t > l.end ? t - l.end : 0;
    return ls.reduce((a, b) => gap(b) < gap(a) ? b : a); // e.g. in the lead-in just before a line: that line
  }

  /// ← / →: the start of the previous / next line.
  void _step(int dir) {
    final s = ref.read(reviewProvider(widget.jobId)).value;
    if (s == null || s.lines.lines.isEmpty) return;
    final t = _nowLineTime;
    final ls = s.lines.lines;
    final ReviewLine? to = dir > 0
        ? ls.where((l) => l.start > t + 0.35).firstOrNull // past the 0.3 s lead-in of a jump
        : ls.where((l) => l.start < t - 0.6).lastOrNull;
    if (to != null) unawaited(_jump(to));
  }

  /// R: the current line again from its start, on the track that is on.
  Future<void> _replay() async {
    final l = _lineNow(), m = ref.read(reviewProvider(widget.jobId)).value?.media;
    if (l == null || m == null) return;
    await _player.seek(_at(l.start - 0.15, m));
    await _player.play();
  }

  /// L: Japanese ↔ English at the same moment (mpv switches tracks without moving).
  void _switchLanguage() {
    final m = ref.read(reviewProvider(widget.jobId)).value?.media;
    final o = m?.originalAudio, d = m?.dubAudio;
    if (o == null || d == null) return;
    final to = _audio == d.index ? o.index : d.index;
    setState(() => _audio = to);
    unawaited(_player.setAudio(to));
    _fsEntry?.markNeedsBuild();
  }

  void _mark() {
    final l = _lineNow();
    if (l != null) ref.read(marksProvider(widget.jobId).notifier).toggle(l.id);
  }

  OverlayEntry? _fsEntry;

  /// Full screen: only the video, over everything (sidebar, panel, toolbar), and the window in macOS full screen.
  Future<void> _toggleFullScreen() async {
    if (_fullScreen) return _exitFullScreen();
    final s = ref.read(reviewProvider(widget.jobId)).value;
    final media = s?.media;
    if (s == null || media == null) return;
    _fsEntry = OverlayEntry(builder: (context) {
      final cur = ref.read(reviewProvider(widget.jobId)).value ?? s;
      return FullScreenPlayer(
        showNames: ref.watch(prefsProvider.select((p) => p.showNames)),
        player: _player,
        media: cur.media ?? media,
        lines: [for (final l in cur.lines.lines) cur.view(l)],
        audio: _audio,
        onAudio: (i) {
          setState(() => _audio = i);
          _player.setAudio(i);
          _fsEntry?.markNeedsBuild();
        },
        onExit: () => unawaited(_exitFullScreen()),
        onKey: _key,
      );
    });
    Overlay.of(context, rootOverlay: true).insert(_fsEntry!);
    setState(() => _fullScreen = true);
    await ref.read(desktopProvider).toggleFullScreen();
  }

  Future<void> _exitFullScreen() async {
    _fsEntry?.remove();
    _fsEntry = null;
    if (!mounted) return;
    setState(() => _fullScreen = false);
    _focus.requestFocus();
    await ref.read(desktopProvider).exitFullScreen();
  }

  /// Typing in a text field (search, an edit): the letters and Space are text, not shortcuts.
  static bool _typing() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText || ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent || _typing()) return KeyEventResult.ignored;
    if (HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed) {
      return KeyEventResult.ignored;
    }
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.space) {
      unawaited(_player.isPlaying ? _player.pause() : _player.play());
    } else if (k == LogicalKeyboardKey.arrowLeft) {
      _step(-1);
    } else if (k == LogicalKeyboardKey.arrowRight) {
      _step(1);
    } else if (k == LogicalKeyboardKey.keyR) {
      unawaited(_replay());
    } else if (k == LogicalKeyboardKey.keyM) {
      _mark();
    } else if (k == LogicalKeyboardKey.keyL) {
      _switchLanguage();
    } else if (k == LogicalKeyboardKey.escape && _sel != null) {
      _closeQuick();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _pick(String kind) {
    final sel = _sel;
    if (sel == null) return;
    if (kind == 'cut_off' || kind == 'keep_original') {  // nothing to choose: a fix at once (Undo takes it back)
      ref.read(reviewProvider(widget.jobId).notifier).quick(kind, sel.ids);
      setState(() => _sel = null);
      return;
    }
    setState(() => _kind = kind);
  }

  /// A quick fix for one line (its Fix… menu or a flag): like picking that line on the timeline.
  void _quickLine(ReviewLine l, String kind) {
    final off = ref.read(reviewProvider(widget.jobId)).value?.media?.lineOffsetS ?? 0;
    setState(() {
      _sel = LaneSelection([l.id], l.start + off, l.end + off);
      _kind = null;
    });
    _pick(kind);
  }

  String? _note;
  Timer? _noteTimer;

  /// A short confirmation at the bottom of the window for a few seconds.
  void _say(String note) {
    _noteTimer?.cancel();
    setState(() => _note = note);
    _noteTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _note = null);
    });
  }

  void _closeQuick() => setState(() {
        _sel = null;
        _kind = null;
      });

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final async = ref.watch(reviewProvider(widget.jobId));
    final jv = ref.watch(queueProvider.select((q) => q.jobs.where((v) => v.job.id == widget.jobId).firstOrNull));
    // a re-dub finished, or the next batch of fixes started by itself: read the new lines, video and fixes
    ref.listen(
        queueProvider.select((q) => switch (q.jobs.where((v) => v.job.id == widget.jobId).firstOrNull?.job) {
              final j? => (j.state, j.fixesQueued),
              null => null,
            }), (prev, next) {
      if (prev == null || next == null) return;
      final finished = prev.$1.isActive && (next.$1 == JobState.done || next.$1 == JobState.partial);
      final nextBatch = prev.$2 && !next.$2;
      if (finished || nextBatch) ref.invalidate(reviewProvider(widget.jobId));
    });
    final s = async.value;
    if (s == null) {
      if (async.hasError) {
        final e = async.error;
        return Center(
          child: Text(e is ApiError ? '${e.message}\n${e.action}' : 'Could not load this job.',
              textAlign: TextAlign.center, style: t.body),
        );
      }
      return const Center(child: ProgressCircle());
    }
    final media = s.media;
    if (media != null) _open(media);
    final job = jv?.job;
    final busy = job != null && job.state.isActive;

    final player = media == null
        ? Center(child: Text('There is no dubbed video yet.', style: t.body))
        : PlayerPanel(
            player: _player,
            media: media,
            lines: [for (final l in s.lines.lines) s.view(l)],
            audio: _audio,
            subtitles: _subs,
            onAudio: (i) {
              setState(() => _audio = i);
              _player.setAudio(i);
            },
            onSubtitles: (i) {
              setState(() => _subs = i);
              _player.setSubtitles(i);
            },
            aiHints: ref.watch(prefsProvider.select((p) => p.showAiHints)),
            showNames: ref.watch(prefsProvider.select((p) => p.showNames)),
            marks: {
              for (final l in s.lines.lines)
                if (ref.watch(marksProvider(widget.jobId)).contains(l.id)) l.id,
            },
            onPrev: () => _step(-1),
            onNext: () => _step(1),
            panelShown: _panel,
            onTogglePanel: () => setState(() => _panel = !_panel),
            fullScreen: _fullScreen,
            onFullScreen: _toggleFullScreen,
            selection: _sel == null ? null : (_sel!.from, _sel!.to),
          );
    final panel = ReviewPanel(
      jobId: widget.jobId,
      state: s,
      current: _current,
      busy: busy,
      redubbing: job?.redubbing ?? false,
      onJump: _jump,
      onPlayLine: _playLine,
      atS: () => _player.positionNow.inMilliseconds / 1000,
      ask: _ask,
      onAsk: (p) => setState(() {
        _ask = p;
        _panel = true;
      }),
      onQuick: _quickLine,
      quickForm: _sel != null && _kind != null
          ? QuickFixForm(
              key: ValueKey('quick-${_kind!}-${_sel!.ids.join(',')}'),
              jobId: widget.jobId,
              kind: _kind!,
              ids: _sel!.ids,
              state: s,
              onDone: _closeQuick,
              onNote: _say,
            )
          : null,
    );

    // a seek-bar quick fix or "Describe a problem" opens in the panel: show it
    final panelOn = _panel || _sel != null && _kind != null;
    final screen = _screen(job, busy, jv, panelOn, player, panel);
    // always a Stack: swapping the tree when the note comes and goes would reset the panel (its tab, open line)
    return Stack(children: [
            screen,
            if (_note != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 24,
              child: Center(
                child: Container(
                  key: const Key('note'),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  decoration: BoxDecoration(
                    color: Brand.card(context),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Brand.border),
                  ),
                  child: OkLine(_note!),
                ),
              ),
            ),
          ]);
  }

  Widget _screen(Job? job, bool busy, JobView? jv, bool panelOn, Widget player, Widget panel) {
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _key,
      child: GestureDetector(
        // a click outside a text field gives the keys back to the player
        behavior: HitTestBehavior.translucent,
        onTapDown: (_) {
          if (!_typing()) _focus.requestFocus();
        },
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (job != null && job.needsChoice)
              ChoiceBanner(job)
            else if (busy && job!.running)
              _RedubBanner(view: jv!),
            Expanded(
              child: LayoutBuilder(builder: (context, c) {
                if (!panelOn) return player;
                if (c.maxWidth >= ReviewView.sideBySide) {
                  final max = c.maxWidth * ReviewView.maxPanelShare;
                  final side = (_panelW ?? (c.maxWidth * 0.38).clamp(300.0, 480.0)).clamp(ReviewView.minPanel, max);
                  return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Expanded(child: player),
                    _PanelEdge(onDrag: (dx) => setState(() => _panelW = (side - dx).clamp(ReviewView.minPanel, max))),
                    SizedBox(width: side, child: panel),
                  ]);
                }
                final top = (c.maxHeight * 0.48).clamp(220.0, 520.0);
                return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  SizedBox(height: top, child: player),
                  const SizedBox(height: 12),
                  Expanded(child: panel),
                ]);
              }),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The side panel's left edge: drag it to make the panel wider or narrower.
class _PanelEdge extends StatelessWidget {
  const _PanelEdge({required this.onDrag});

  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        key: const Key('panel-edge'),
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => onDrag(d.delta.dx),
        child: SizedBox(
          width: 13,
          child: Center(
            child: Container(width: 1, color: MacosTheme.of(context).dividerColor),
          ),
        ),
      ),
    );
  }
}

class _RedubBanner extends StatelessWidget {
  const _RedubBanner({required this.view});

  final JobView view;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final j = view.job;
    final eta = view.live?.etaS ?? j.etaNow;
    final pct = j.progressPercent;
    return Container(
      key: const Key('redub-banner'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Brand.strong(context).withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
          [
            j.redubFixes != null ? j.redubText : 'Re-dubbing: ${j.statusLabel}',
            if (pct != null) '$pct %',
            if (eta != null) eta < 60 ? 'less than a minute left' : 'about ${timeLeft(eta)} left',
          ].join('  ·  '),
          style: t.body,
        ),
        const SizedBox(height: 6),
        if (pct != null) ProgressBar(value: pct.clamp(0, 100).toDouble()) else const ProgressCircle(radius: 7),
        const SizedBox(height: 4),
        Text('You can keep watching; the video is replaced when it is ready.', style: t.caption1),
      ]),
    );
  }
}

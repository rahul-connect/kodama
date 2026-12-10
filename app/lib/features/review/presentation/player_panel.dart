import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../data/dub_player.dart';

/// The video, the seek bar (one thin tick per line, marked lines and fixes highlighted, chapters; hover a tick
/// for its text; drag across it to pick lines for a fix) and the controls: play, previous / next line, time,
/// chapter, audio and subtitle menus, shortcuts, the side panel and full screen.
class PlayerPanel extends StatefulWidget {
  const PlayerPanel({
    super.key,
    required this.player,
    required this.media,
    required this.lines,
    required this.audio,
    required this.subtitles,
    required this.onAudio,
    required this.onSubtitles,
    this.selection,
    this.onSelect,
    this.menu,
    this.aiHints = false,
    this.marks = const {},
    this.onPrev,
    this.onNext,
    this.panelShown = true,
    this.onTogglePanel,
    this.fullScreen = false,
    this.onFullScreen,
  });

  /// The selected stretch on the seek bar (video seconds), if any.
  final (double, double)? selection;

  /// A drag across the seek bar, in video seconds.
  final void Function(double from, double to)? onSelect;

  /// The fix menu for the selection, under the seek bar.
  final Widget? menu;

  final DubPlayer player;
  final MediaInfo media;

  /// Settings → "Show AI quality hints in the list": small grey marks where the AI suggests checking.
  final bool aiHints;
  final List<ReviewLine> lines;

  /// Lines the user marked (M).
  final Set<int> marks;
  final int audio;
  final int? subtitles;
  final ValueChanged<int> onAudio;
  final ValueChanged<int?> onSubtitles;
  final VoidCallback? onPrev, onNext;
  final bool panelShown, fullScreen;
  final VoidCallback? onTogglePanel, onFullScreen;

  @override
  State<PlayerPanel> createState() => _PlayerPanelState();
}

class _PlayerPanelState extends State<PlayerPanel> {
  bool _shortcuts = false;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final media = widget.media;
    final lines = widget.lines;
    final player = widget.player;
    final dur = media.durationS ?? (lines.isEmpty ? 60 : lines.last.end + media.lineOffsetS + 5);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Stack(fit: StackFit.expand, children: [
            ColoredBox(color: const Color(0xFF000000), child: player.view()),
            if (_shortcuts)
              Positioned(right: 10, bottom: 10, child: ShortcutsPopover(onClose: () => setState(() => _shortcuts = false))),
          ]),
        ),
      ),
      const SizedBox(height: 6),
      StreamBuilder<Duration>(
        stream: player.position,
        builder: (context, snap) => SeekBar(
          key: const Key('timeline'),
          duration: dur,
          position: (snap.data ?? player.positionNow).inMilliseconds / 1000,
          media: media,
          lines: lines,
          marks: widget.marks,
          selection: widget.selection,
          onSelect: widget.onSelect,
          aiHints: widget.aiHints,
          onSeek: (s) => player.seek(Duration(milliseconds: (s * 1000).round())),
        ),
      ),
      ?widget.menu,
      if (media.partial && media.dubEndS != null)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('Dubbed up to ${clock(media.dubEndS!)}; the rest is still the original.',
              key: const Key('partial-note'), style: t.caption1.copyWith(color: CupertinoColors.systemOrange)),
        ),
      const SizedBox(height: 4),
      LayoutBuilder(builder: (context, c) {
        final roomy = c.maxWidth >= 620;
        return Row(children: [
          StreamBuilder<bool>(
            stream: player.playing,
            builder: (context, snap) {
              final playing = snap.data ?? player.isPlaying;
              return IconBtn(
                key: const Key('play'),
                icon: playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
                tooltip: playing ? 'Pause (Space)' : 'Play (Space)',
                onPressed: () => playing ? player.pause() : player.play(),
              );
            },
          ),
          IconBtn(
            key: const Key('prev-line'),
            icon: CupertinoIcons.backward_end_fill,
            tooltip: 'Previous line (←)',
            onPressed: widget.onPrev,
          ),
          IconBtn(
            key: const Key('next-line'),
            icon: CupertinoIcons.forward_end_fill,
            tooltip: 'Next line (→)',
            onPressed: widget.onNext,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: StreamBuilder<Duration>(
              stream: player.position,
              builder: (context, snap) => Text(
                '${clock((snap.data ?? player.positionNow).inMilliseconds / 1000)} / ${clock(dur)}',
                key: const Key('time'),
                maxLines: 1,
                overflow: TextOverflow.fade,
                softWrap: false,
                style: t.caption1.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          ),
          const Spacer(),
          if (media.chapters.length > 1)
            MenuPick<int>(
              key: const Key('chapters'),
              icon: CupertinoIcons.list_bullet,
              tooltip: 'Go to a chapter',
              label: roomy ? 'Chapters' : '',
              items: {for (final (i, ch) in media.chapters.indexed) i: ch.title.isEmpty ? 'Chapter ${i + 1}' : ch.title},
              onChanged: (i) => player.seek(Duration(milliseconds: (media.chapters[i].startS * 1000).round())),
            ),
          if (media.audio.isNotEmpty)
            MenuPick<int>(
              key: const Key('audio'),
              icon: CupertinoIcons.speaker_2_fill,
              tooltip: 'Audio (L switches Japanese ↔ English)',
              value: widget.audio,
              label: roomy ? null : '',
              items: {for (final a in media.audio) a.index: a.label},
              onChanged: widget.onAudio,
            ),
          MenuPick<int>(
            key: const Key('subtitles'),
            icon: CupertinoIcons.captions_bubble,
            tooltip: 'Subtitles',
            value: widget.subtitles ?? -1,
            label: roomy ? null : '',
            items: {-1: 'Off', for (final s in media.subtitles) s.index: s.label},
            onChanged: (i) => widget.onSubtitles(i < 0 ? null : i),
          ),
          IconBtn(
            key: const Key('shortcuts'),
            icon: CupertinoIcons.keyboard,
            tooltip: 'Keyboard shortcuts',
            selected: _shortcuts,
            onPressed: () => setState(() => _shortcuts = !_shortcuts),
          ),
          if (widget.onTogglePanel != null)
            IconBtn(
              key: const Key('toggle-panel'),
              icon: CupertinoIcons.sidebar_right,
              tooltip: widget.panelShown ? 'Hide the side panel' : 'Show the side panel',
              selected: widget.panelShown,
              onPressed: widget.onTogglePanel,
            ),
          if (widget.onFullScreen != null)
            IconBtn(
              key: const Key('fullscreen'),
              icon: widget.fullScreen
                  ? CupertinoIcons.arrow_down_right_arrow_up_left
                  : CupertinoIcons.arrow_up_left_arrow_down_right,
              tooltip: widget.fullScreen ? 'Exit full screen' : 'Full screen',
              onPressed: widget.onFullScreen,
            ),
        ]);
      }),
    ]);
  }
}

/// The keyboard shortcuts of Watch & review.
const reviewShortcuts = [
  ('Space', 'Play / pause'),
  ('← →', 'Previous / next line'),
  ('R', 'Replay the line'),
  ('M', 'Mark the line'),
  ('L', 'Japanese ↔ English audio, at the same moment'),
];

class ShortcutsPopover extends StatelessWidget {
  const ShortcutsPopover({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Container(
      key: const Key('shortcuts-popover'),
      width: 290,
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 10),
      decoration: BoxDecoration(
        color: MacosTheme.of(context).canvasColor,
        borderRadius: const BorderRadius.all(Radius.circular(8)),
        boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 12, offset: Offset(0, 3))],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text('Shortcuts', style: t.headline)),
          IconBtn(icon: CupertinoIcons.xmark, tooltip: 'Close', controlSize: ControlSize.small, onPressed: onClose),
        ]),
        const SizedBox(height: 4),
        for (final (k, what) in reviewShortcuts)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                width: 52,
                padding: const EdgeInsets.symmetric(vertical: 1),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  border: Border.all(color: Brand.strong(context).withValues(alpha: 0.25)),
                  borderRadius: const BorderRadius.all(Radius.circular(4)),
                ),
                child: Text(k, style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(what, style: t.caption1)),
            ]),
          ),
      ]),
    );
  }
}

/// The seek bar. Click to go somewhere, drag the playhead to scrub; drag anywhere else to pick the lines of that
/// stretch for a fix. One thin tick per line (marked lines tall and strong, lines with a fix waiting blue, lines
/// the AI suggests checking a grey dot when that setting is on); chapters are gaps in the bar; in a partial dub
/// the part after the end of the dub is hatched. Hover a tick to see the line.
class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.duration,
    required this.position,
    required this.media,
    required this.lines,
    required this.onSeek,
    this.marks = const {},
    this.selection,
    this.onSelect,
    this.aiHints = false,
  });

  final bool aiHints;
  final double duration, position;
  final MediaInfo media;
  final List<ReviewLine> lines;
  final Set<int> marks;
  final ValueChanged<double> onSeek;
  final (double, double)? selection;
  final void Function(double from, double to)? onSelect;

  static const height = 30.0;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? _down, _from, _to;
  bool _scrub = false;
  (double, String)? _hover; // x, text

  double _x(double s, double w) => (s / (widget.duration <= 0 ? 1 : widget.duration)).clamp(0.0, 1.0) * w;
  double _at(double x, double w) => (x / w).clamp(0.0, 1.0) * widget.duration;

  void _hoverAt(double x, double w) {
    final off = widget.media.lineOffsetS;
    String? label;
    var best = 6.0;
    for (final l in widget.lines) {
      final d = (_x(l.start + off, w) - x).abs();
      if (d < best) {
        best = d;
        label = '${clock(l.start + off)}  ${l.character ?? 'Unknown'}: ${l.skip ? '(original voice)' : l.dubText}';
      }
    }
    for (final ch in widget.media.chapters.skip(1)) {
      if ((_x(ch.startS, w) - x).abs() < 4) label = '${clock(ch.startS)}  Chapter: ${ch.title}';
    }
    final next = label == null ? null : (x, label);
    if (next?.$2 != _hover?.$2) setState(() => _hover = next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final t = theme.typography;
    final strong = Brand.strong(context);
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      final off = widget.media.lineOffsetS;
      final dubEnd = widget.media.partial ? widget.media.dubEndS : null;
      final sel = _from != null && _to != null ? (_from!, _to!) : widget.selection;
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        onHover: (e) => _hoverAt(e.localPosition.dx, w),
        onExit: (_) => setState(() => _hover = null),
        child: GestureDetector(
          key: const Key('lane'),
          behavior: HitTestBehavior.opaque,
          onTapUp: (d) => widget.onSeek(_at(d.localPosition.dx, w)),
          // where the press began, not where the drag was recognised (after a few pixels of movement)
          onHorizontalDragDown: (d) => _down = d.localPosition.dx,
          onHorizontalDragStart: (d) {
            final x0 = _down ?? d.localPosition.dx;
            _scrub = widget.onSelect == null || (x0 - _x(widget.position, w)).abs() <= 10;
            if (_scrub) {
              widget.onSeek(_at(d.localPosition.dx, w));
            } else {
              setState(() {
                _from = _at(x0, w);
                _to = _at(d.localPosition.dx, w);
              });
            }
          },
          onHorizontalDragUpdate: (d) {
            if (_scrub) {
              widget.onSeek(_at(d.localPosition.dx, w));
            } else {
              setState(() => _to = _at(d.localPosition.dx, w));
            }
          },
          onHorizontalDragEnd: (_) {
            final (a, b) = (_from, _to);
            setState(() => _from = _to = null);
            if (!_scrub && a != null && b != null) widget.onSelect?.call(a, b);
            _scrub = false;
          },
          child: SizedBox(
            height: SeekBar.height,
            child: Stack(clipBehavior: Clip.none, children: [
              // the ticks change rarely: their own layer, not repainted with the playhead
              RepaintBoundary(
                child: CustomPaint(
                  size: Size(w, SeekBar.height),
                  painter: _TicksPainter(
                    duration: widget.duration,
                    ticks: [
                      for (final l in widget.lines)
                        (
                          l.start + off,
                          widget.marks.contains(l.id) ? 2 : l.pending ? 1 : 0,
                          widget.aiHints && l.flagged,
                        ),
                    ],
                    chapters: [for (final ch in widget.media.chapters.skip(1)) ch.startS],
                    dubEnd: dubEnd,
                    plain: strong.withValues(alpha: 0.45),
                    strong: strong,
                    track: theme.brightness.isDark ? const Color(0x33FFFFFF) : const Color(0x1F000000),
                    gap: theme.canvasColor,
                  ),
                ),
              ),
              CustomPaint(
                size: Size(w, SeekBar.height),
                painter: _HeadPainter(
                  duration: widget.duration,
                  position: widget.position,
                  selection: sel,
                  accent: strong,
                  select: CupertinoColors.systemBlue,
                ),
              ),
              if (dubEnd != null)
                Positioned(
                  key: const Key('partial-marker'),
                  left: _x(dubEnd, w) - 1,
                  top: 6,
                  bottom: 6,
                  child: const MacosTooltip(
                    message: 'The dub ends here',
                    child: SizedBox(width: 3, child: ColoredBox(color: CupertinoColors.systemOrange)),
                  ),
                ),
              if (_hover case (final x, final text))
                Positioned(
                  key: const Key('tick-label'),
                  left: (x - 120).clamp(0.0, (w - 240).clamp(0.0, double.infinity)),
                  bottom: SeekBar.height + 2,
                  child: IgnorePointer(
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 240),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: Brand.ink.withValues(alpha: 0.92),
                        borderRadius: const BorderRadius.all(Radius.circular(5)),
                      ),
                      child: Text(text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: t.caption1.copyWith(color: CupertinoColors.white)),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      );
    });
  }
}

class _TicksPainter extends CustomPainter {
  _TicksPainter({
    required this.duration,
    required this.ticks,
    required this.chapters,
    required this.dubEnd,
    required this.plain,
    required this.strong,
    required this.track,
    required this.gap,
  });

  final double duration;

  /// (video seconds, 0 plain / 1 fix waiting / 2 marked, AI suggests checking)
  final List<(double, int, bool)> ticks;
  final List<double> chapters;
  final double? dubEnd;
  final Color plain, strong, track, gap;

  @override
  void paint(Canvas canvas, Size size) {
    double x(double s) => (s / (duration <= 0 ? 1 : duration)).clamp(0.0, 1.0) * size.width;
    final mid = size.height / 2;
    canvas.drawRRect(RRect.fromLTRBR(0, mid - 2, size.width, mid + 2, const Radius.circular(2)), Paint()..color = track);
    if (dubEnd != null) {
      final from = x(dubEnd!);
      canvas.save();
      canvas.clipRect(Rect.fromLTRB(from, mid - 2, size.width, mid + 2));
      final p = Paint()
        ..color = CupertinoColors.systemOrange.withValues(alpha: 0.6)
        ..strokeWidth = 1.5;
      for (var i = from - 8; i < size.width; i += 5) {
        canvas.drawLine(Offset(i, mid + 2), Offset(i + 6, mid - 2), p);
      }
      canvas.restore();
    }
    final pPlain = Paint()
      ..color = plain
      ..strokeWidth = 1;
    final pFix = Paint()
      ..color = CupertinoColors.systemBlue
      ..strokeWidth = 1.5;
    final pMark = Paint()
      ..color = strong
      ..strokeWidth = 2;
    final pHint = Paint()..color = CupertinoColors.systemGrey;
    for (final (s, kind, hint) in ticks) {
      final tx = x(s);
      switch (kind) {
        case 2:
          canvas.drawLine(Offset(tx, mid - 10), Offset(tx, mid + 10), pMark);
        case 1:
          canvas.drawLine(Offset(tx, mid - 8), Offset(tx, mid + 4), pFix);
        default:
          canvas.drawLine(Offset(tx, mid - 8), Offset(tx, mid - 3), pPlain);
      }
      if (hint) canvas.drawCircle(Offset(tx, mid + 7), 1.6, pHint);
    }
    final pGap = Paint()
      ..color = gap
      ..strokeWidth = 2;
    for (final c in chapters) {
      canvas.drawLine(Offset(x(c), mid - 3), Offset(x(c), mid + 3), pGap);
    }
  }

  @override
  bool shouldRepaint(_TicksPainter o) =>
      o.duration != duration || o.dubEnd != dubEnd || o.strong != strong || o.track != track ||
      o.ticks.length != ticks.length || !_same(o.ticks, ticks) || o.chapters.length != chapters.length;

  static bool _same(List<(double, int, bool)> a, List<(double, int, bool)> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class _HeadPainter extends CustomPainter {
  _HeadPainter({
    required this.duration,
    required this.position,
    required this.selection,
    required this.accent,
    required this.select,
  });

  final double duration, position;
  final (double, double)? selection;
  final Color accent, select;

  @override
  void paint(Canvas canvas, Size size) {
    double x(double s) => (s / (duration <= 0 ? 1 : duration)).clamp(0.0, 1.0) * size.width;
    final mid = size.height / 2;
    if (selection case (final a, final b)) {
      final l = x(a < b ? a : b), r = x(a < b ? b : a);
      canvas.drawRRect(RRect.fromLTRBR(l - 1, 2, (r - l < 2 ? l + 2 : r) + 1, size.height - 2, const Radius.circular(3)),
          Paint()..color = select.withValues(alpha: 0.22));
    }
    canvas.drawRRect(RRect.fromLTRBR(0, mid - 2, x(position), mid + 2, const Radius.circular(2)), Paint()..color = accent);
    canvas.drawCircle(Offset(x(position), mid), 6, Paint()..color = const Color(0xFFFFFFFF));
    canvas.drawCircle(
        Offset(x(position), mid),
        6,
        Paint()
          ..color = accent
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5);
  }

  @override
  bool shouldRepaint(_HeadPainter o) =>
      o.position != position || o.duration != duration || o.selection != selection || o.accent != accent;
}

/// Full screen (M8b): only the video, like a normal video player — no sidebar, side panel or window chrome. The
/// controls (play, time, the seek bar, audio, exit) show while the mouse moves and hide after a moment;
/// Esc (or the button) exits. Space, ← → and L keep working.
class FullScreenPlayer extends StatefulWidget {
  const FullScreenPlayer({
    super.key,
    required this.player,
    required this.media,
    required this.lines,
    required this.audio,
    required this.onAudio,
    required this.onExit,
    required this.onKey,
  });

  final DubPlayer player;
  final MediaInfo media;
  final List<ReviewLine> lines;
  final int? audio;
  final ValueChanged<int> onAudio;
  final VoidCallback onExit;
  final KeyEventResult Function(FocusNode, KeyEvent) onKey;

  static const hideAfter = Duration(milliseconds: 2500);

  @override
  State<FullScreenPlayer> createState() => _FullScreenPlayerState();
}

class _FullScreenPlayerState extends State<FullScreenPlayer> {
  final _focus = FocusNode(debugLabel: 'full screen');
  bool _controls = true;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _wake();
    // the keys come here, not to the page underneath (autofocus alone keeps the page's focus)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  void _wake() {
    _timer?.cancel();
    if (!_controls) setState(() => _controls = true);
    _timer = Timer(FullScreenPlayer.hideAfter, () {
      if (mounted) setState(() => _controls = false);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _focus.dispose();
    super.dispose();
  }

  KeyEventResult _key(FocusNode n, KeyEvent e) {
    if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
      widget.onExit();
      return KeyEventResult.handled;
    }
    _wake();
    return widget.onKey(n, e);
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final player = widget.player;
    final media = widget.media;
    final lines = widget.lines;
    final dur = media.durationS ?? (lines.isEmpty ? 60 : lines.last.end + media.lineOffsetS + 5);
    const white = Color(0xFFFFFFFF);
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _key,
      child: MouseRegion(
        key: const Key('fullscreen-view'),
        cursor: _controls ? MouseCursor.defer : SystemMouseCursors.none,
        onHover: (_) => _wake(),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            _focus.requestFocus();
            _wake();
          },
          onDoubleTap: widget.onExit,
          child: ColoredBox(
            color: const Color(0xFF000000),
            child: Stack(fit: StackFit.expand, children: [
              player.view(),
              AnimatedOpacity(
                opacity: _controls ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_controls,
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: Container(
                      key: const Key('fullscreen-controls'),
                      padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                            colors: [Color(0x00000000), Color(0xB0000000)]),
                      ),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        StreamBuilder<Duration>(
                          stream: player.position,
                          builder: (context, snap) => SeekBar(
                            key: const Key('fullscreen-timeline'),
                            duration: dur,
                            position: (snap.data ?? player.positionNow).inMilliseconds / 1000,
                            media: media,
                            lines: lines,
                            onSeek: (s) => player.seek(Duration(milliseconds: (s * 1000).round())),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Row(children: [
                          StreamBuilder<bool>(
                            stream: player.playing,
                            builder: (context, snap) {
                              final playing = snap.data ?? player.isPlaying;
                              return IconBtn(
                                key: const Key('fullscreen-play'),
                                icon: playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
                                tooltip: playing ? 'Pause (Space)' : 'Play (Space)',
                                color: white,
                                onPressed: () => playing ? player.pause() : player.play(),
                              );
                            },
                          ),
                          const SizedBox(width: 8),
                          StreamBuilder<Duration>(
                            stream: player.position,
                            builder: (context, snap) => Text(
                              '${clock((snap.data ?? player.positionNow).inMilliseconds / 1000)} / ${clock(dur)}',
                              style: t.caption1.copyWith(color: white, fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          ),
                          const Spacer(),
                          if (media.audio.isNotEmpty)
                            MenuPick<int>(
                              key: const Key('fullscreen-audio'),
                              icon: CupertinoIcons.speaker_2_fill,
                              tooltip: 'Audio (L switches Japanese ↔ English)',
                              value: widget.audio,
                              color: white,
                              items: {for (final a in media.audio) a.index: a.label},
                              onChanged: widget.onAudio,
                            ),
                          IconBtn(
                            key: const Key('fullscreen-exit'),
                            icon: CupertinoIcons.arrow_down_right_arrow_up_left,
                            tooltip: 'Exit full screen (Esc)',
                            color: white,
                            onPressed: widget.onExit,
                          ),
                        ]),
                      ]),
                    ),
                  ),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

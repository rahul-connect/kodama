import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../data/dub_player.dart';

/// The video, a timeline (chapters, flagged / fixed lines, where a partial dub ends) and the controls:
/// play, time, chapter, audio track, subtitles.
class PlayerPanel extends StatelessWidget {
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
  });

  /// The selected stretch on the lines lane (video seconds), if any.
  final (double, double)? selection;

  /// Click (from == to) or drag on the lines lane, in video seconds.
  final void Function(double from, double to)? onSelect;

  /// The quick-fix menu for the selection, under the timeline.
  final Widget? menu;

  final DubPlayer player;
  final MediaInfo media;

  /// Settings → "Show AI quality hints in the list": neutral marks on the timeline where the AI suggests checking.
  final bool aiHints;
  final List<ReviewLine> lines;
  final int audio;
  final int? subtitles;
  final ValueChanged<int> onAudio;
  final ValueChanged<int?> onSubtitles;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dur = media.durationS ?? (lines.isEmpty ? 60 : lines.last.end + media.lineOffsetS + 5);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: ColoredBox(color: const Color(0xFF000000), child: player.view()),
        ),
      ),
      const SizedBox(height: 8),
      StreamBuilder<Duration>(
        stream: player.position,
        builder: (context, snap) => Timeline(
          key: const Key('timeline'),
          duration: dur,
          position: (snap.data ?? player.positionNow).inMilliseconds / 1000,
          media: media,
          lines: lines,
          selection: selection,
          onSelect: onSelect,
          aiHints: aiHints,
          onSeek: (s) => player.seek(Duration(milliseconds: (s * 1000).round())),
        ),
      ),
      ?menu,
      if (media.partial && media.dubEndS != null)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('Dubbed up to ${clock(media.dubEndS!)}; the rest is still the original.',
              key: const Key('partial-note'), style: t.caption1.copyWith(color: CupertinoColors.systemOrange)),
        ),
      const SizedBox(height: 6),
      Wrap(
        spacing: 10,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          StreamBuilder<bool>(
            stream: player.playing,
            builder: (context, snap) {
              final playing = snap.data ?? player.isPlaying;
              return MacosIconButton(
                key: const Key('play'),
                semanticLabel: playing ? 'Pause' : 'Play',
                icon: MacosIcon(playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill, size: 18),
                onPressed: () => playing ? player.pause() : player.play(),
              );
            },
          ),
          StreamBuilder<Duration>(
            stream: player.position,
            builder: (context, snap) => Text(
              '${clock((snap.data ?? player.positionNow).inMilliseconds / 1000)} / ${clock(dur)}',
              key: const Key('time'),
              style: t.body.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
          if (media.chapters.length > 1)
            _Menu<int>(
              key: const Key('chapters'),
              label: 'Chapter',
              value: null,
              items: {for (final (i, c) in media.chapters.indexed) i: c.title},
              onChanged: (i) => player.seek(Duration(milliseconds: (media.chapters[i].startS * 1000).round())),
            ),
          if (media.audio.isNotEmpty)
            _Menu<int>(
              key: const Key('audio'),
              label: 'Audio',
              value: audio,
              items: {for (final a in media.audio) a.index: a.label},
              onChanged: onAudio,
            ),
          _Menu<int>(
            key: const Key('subtitles'),
            label: 'Subtitles',
            value: subtitles ?? -1,
            items: {-1: 'Off', for (final s in media.subtitles) s.index: s.label},
            onChanged: (i) => onSubtitles(i < 0 ? null : i),
          ),
        ],
      ),
    ]);
  }
}

String _short(String s) => s.length <= 24 ? s : '${s.substring(0, 23)}…';

class _Menu<T> extends StatelessWidget {
  const _Menu({super.key, required this.label, required this.value, required this.items, required this.onChanged});

  final String label;
  final T? value;
  final Map<T, String> items;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text('$label ', style: t.caption1),
      // macos_ui's popup button sizes itself to its longest item and overflows when squeezed:
      // labels are kept short instead (the Wrap around the controls moves it to the next row).
      MacosPopupButton<T>(
        value: value,
        hint: Text('Go to…', style: t.body),
        onChanged: (v) => v == null ? null : onChanged(v),
        items: [
          for (final e in items.entries)
            MacosPopupMenuItem<T>(value: e.key, child: Text(_short(e.value))),
        ],
      ),
    ]);
  }
}

/// The time bar: click or drag to seek. Chapter starts are ticks, lines the AI suggests checking small grey marks
/// (only with Settings → "Show AI quality hints in the list"), fixed lines
/// blue marks; in a partial dub the part after the end of the dub is hatched. Above it, the lines lane: one
/// block per dubbed line; click a moment or drag a range there to pick lines for a quick fix.
class Timeline extends StatelessWidget {
  const Timeline({
    super.key,
    required this.duration,
    required this.position,
    required this.media,
    required this.lines,
    required this.onSeek,
    this.selection,
    this.onSelect,
    this.aiHints = false,
  });

  final bool aiHints;
  final double duration, position;
  final MediaInfo media;
  final List<ReviewLine> lines;
  final ValueChanged<double> onSeek;
  final (double, double)? selection;
  final void Function(double from, double to)? onSelect;

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (onSelect != null)
        _Lane(duration: duration, media: media, lines: lines, selection: selection, onSelect: onSelect!),
      _bar(context),
    ]);
  }

  Widget _bar(BuildContext context) {
    final theme = MacosTheme.of(context);
    return LayoutBuilder(builder: (context, c) {
      void seekAt(double x) => onSeek((x / c.maxWidth).clamp(0.0, 1.0) * duration);
      final dubEnd = media.partial ? media.dubEndS : null;
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => seekAt(d.localPosition.dx),
          onHorizontalDragUpdate: (d) => seekAt(d.localPosition.dx),
          child: SizedBox(
            height: 26,
            child: Stack(clipBehavior: Clip.none, children: [
              CustomPaint(
                size: Size(c.maxWidth, 26),
                painter: _TimelinePainter(
                  duration: duration,
                  position: position,
                  chapters: [for (final ch in media.chapters.skip(1)) ch.startS],
                  flagged: aiHints ? [for (final l in lines.where((l) => l.flagged)) l.start + media.lineOffsetS] : const [],
                  fixed: [for (final l in lines.where((l) => l.pending)) l.start + media.lineOffsetS],
                  dubEnd: dubEnd,
                  accent: theme.primaryColor,
                  track: theme.brightness.isDark ? const Color(0x33FFFFFF) : const Color(0x22000000),
                ),
              ),
              if (dubEnd != null)
                Positioned(
                  key: const Key('partial-marker'),
                  left: (dubEnd / duration).clamp(0.0, 1.0) * c.maxWidth - 1,
                  top: 0,
                  bottom: 0,
                  child: const MacosTooltip(
                    message: 'The dub ends here',
                    child: SizedBox(width: 3, child: ColoredBox(color: CupertinoColors.systemOrange)),
                  ),
                ),
            ]),
          ),
        ),
      );
    });
  }
}

/// The lines lane above the time bar.
class _Lane extends StatefulWidget {
  const _Lane({required this.duration, required this.media, required this.lines, required this.selection, required this.onSelect});

  final double duration;
  final MediaInfo media;
  final List<ReviewLine> lines;
  final (double, double)? selection;
  final void Function(double from, double to) onSelect;

  @override
  State<_Lane> createState() => _LaneState();
}

class _LaneState extends State<_Lane> {
  double? _from, _to, _down;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    return LayoutBuilder(builder: (context, c) {
      double at(double x) => (x / c.maxWidth).clamp(0.0, 1.0) * widget.duration;
      final sel = _from != null && _to != null ? (_from!, _to!) : widget.selection;
      return MacosTooltip(
        message: 'Click a line or drag across lines to fix them',
        child: MouseRegion(
          cursor: SystemMouseCursors.precise,
          child: GestureDetector(
            key: const Key('lane'),
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) => widget.onSelect(at(d.localPosition.dx), at(d.localPosition.dx)),
            // where the press began, not where the drag was recognised (after a few pixels of movement)
            onHorizontalDragDown: (d) => _down = at(d.localPosition.dx),
            onHorizontalDragStart: (d) => setState(() {
              _from = _down ?? at(d.localPosition.dx);
              _to = at(d.localPosition.dx);
            }),
            onHorizontalDragUpdate: (d) => setState(() => _to = at(d.localPosition.dx)),
            onHorizontalDragEnd: (_) {
              final (a, b) = (_from, _to);
              setState(() => _from = _to = null);
              if (a != null && b != null) widget.onSelect(a, b);
            },
            child: SizedBox(
              height: 18,
              child: CustomPaint(
                size: Size(c.maxWidth, 18),
                painter: _LanePainter(
                  duration: widget.duration,
                  blocks: [
                    for (final l in widget.lines)
                      (l.start + widget.media.lineOffsetS, l.end + widget.media.lineOffsetS,
                          l.pending ? 2 : (l.skip ? 3 : 0)),
                  ],
                  selection: sel,
                  accent: theme.primaryColor,
                  plain: theme.brightness.isDark ? const Color(0x55FFFFFF) : const Color(0x33000000),
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}

class _LanePainter extends CustomPainter {
  _LanePainter({required this.duration, required this.blocks, required this.selection, required this.accent, required this.plain});

  final double duration;
  final List<(double, double, int)> blocks; // start, end, kind: 0 plain, 2 fix waiting, 3 original voice
  final (double, double)? selection;
  final Color accent, plain;

  @override
  void paint(Canvas canvas, Size size) {
    double x(double s) => (s / (duration <= 0 ? 1 : duration)).clamp(0.0, 1.0) * size.width;
    if (selection case (final a, final b)) {
      final l = x(a < b ? a : b), r = x(a < b ? b : a);
      canvas.drawRect(Rect.fromLTRB(l - 1, 0, (r - l < 2 ? l + 2 : r) + 1, size.height), Paint()..color = accent.withValues(alpha: 0.25));
    }
    for (final (a, b, k) in blocks) {
      final color = switch (k) {
        2 => CupertinoColors.activeBlue,
        3 => CupertinoColors.systemGrey,
        _ => plain,
      };
      final l = x(a), r = x(b);
      canvas.drawRRect(RRect.fromLTRBR(l, 5, (r - l < 2 ? l + 2 : r), size.height - 5, const Radius.circular(2)),
          Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(_LanePainter o) =>
      o.selection != selection || o.blocks.length != blocks.length || o.duration != duration || o.accent != accent ||
      !_sameKinds(o.blocks, blocks);

  static bool _sameKinds(List<(double, double, int)> a, List<(double, double, int)> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i].$3 != b[i].$3) return false;
    }
    return true;
  }
}

class _TimelinePainter extends CustomPainter {
  _TimelinePainter({
    required this.duration,
    required this.position,
    required this.chapters,
    required this.flagged,
    required this.fixed,
    required this.dubEnd,
    required this.accent,
    required this.track,
  });

  final double duration, position;
  final List<double> chapters, flagged, fixed;
  final double? dubEnd;
  final Color accent, track;

  @override
  void paint(Canvas canvas, Size size) {
    double x(double s) => (s / (duration <= 0 ? 1 : duration)).clamp(0.0, 1.0) * size.width;
    final mid = size.height / 2;
    final bar = RRect.fromLTRBR(0, mid - 3, size.width, mid + 3, const Radius.circular(3));
    canvas.drawRRect(bar, Paint()..color = track);
    if (dubEnd != null) {  // not dubbed yet: hatched
      final from = x(dubEnd!);
      canvas.save();
      canvas.clipRect(Rect.fromLTRB(from, mid - 3, size.width, mid + 3));
      final p = Paint()
        ..color = CupertinoColors.systemOrange.withValues(alpha: 0.55)
        ..strokeWidth = 1.5;
      for (var i = from - 8; i < size.width; i += 5) {
        canvas.drawLine(Offset(i, mid + 3), Offset(i + 6, mid - 3), p);
      }
      canvas.restore();
    }
    canvas.drawRRect(RRect.fromLTRBR(0, mid - 3, x(position), mid + 3, const Radius.circular(3)), Paint()..color = accent);
    final tick = Paint()
      ..color = track.withValues(alpha: 0.9)
      ..strokeWidth = 1.5;
    for (final c in chapters) {
      canvas.drawLine(Offset(x(c), mid - 8, ), Offset(x(c), mid + 8), tick);
    }
    for (final f in flagged) {
      canvas.drawCircle(Offset(x(f), 3), 2, Paint()..color = CupertinoColors.systemGrey);
    }
    for (final f in fixed) {
      canvas.drawCircle(Offset(x(f), size.height - 3), 2.5, Paint()..color = CupertinoColors.activeBlue);
    }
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
  bool shouldRepaint(_TimelinePainter o) =>
      o.position != position || o.duration != duration || o.dubEnd != dubEnd || o.flagged.length != flagged.length ||
      o.fixed.length != fixed.length || o.accent != accent;
}

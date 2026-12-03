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
  });

  final DubPlayer player;
  final MediaInfo media;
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
          onSeek: (s) => player.seek(Duration(milliseconds: (s * 1000).round())),
        ),
      ),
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

/// The time bar: click or drag to seek. Chapter starts are ticks, flagged lines orange marks, fixed lines
/// blue marks; in a partial dub the part after the end of the dub is hatched.
class Timeline extends StatelessWidget {
  const Timeline({
    super.key,
    required this.duration,
    required this.position,
    required this.media,
    required this.lines,
    required this.onSeek,
  });

  final double duration, position;
  final MediaInfo media;
  final List<ReviewLine> lines;
  final ValueChanged<double> onSeek;

  @override
  Widget build(BuildContext context) {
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
                  flagged: [for (final l in lines.where((l) => l.flagged)) l.start + media.lineOffsetS],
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
      canvas.drawCircle(Offset(x(f), 3), 2.5, Paint()..color = CupertinoColors.systemOrange);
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

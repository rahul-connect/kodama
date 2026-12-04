import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/ui/brand.dart';
import '../../../core/api/models.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../queue/application/queue_controller.dart';
import '../../queue/presentation/job_tile.dart' show timeLeft;
import '../application/review_controller.dart';
import '../data/dub_player.dart';
import 'player_panel.dart';
import 'quick_fix.dart';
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
        title: Text(job?.title ?? 'Review'),
        titleWidth: 420,
        leading: MacosTooltip(
          message: 'Back to the library',
          child: MacosIconButton(
            key: const Key('back'),
            icon: const MacosIcon(CupertinoIcons.chevron_left),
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

  /// Side by side from this width; below it the video is above the lines.
  static const sideBySide = 1050.0;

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
  String? _describe;

  @override
  void initState() {
    super.initState();
    _pos = _player.position.listen(_follow);
  }

  @override
  void dispose() {
    _pos?.cancel();
    _lineStop?.cancel();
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

  void _select(ReviewState s, MediaInfo m, double from, double to) {
    final ids = s.linesIn(from - m.lineOffsetS, to - m.lineOffsetS);
    setState(() {
      _sel = LaneSelection(ids, from < to ? from : to, from < to ? to : from);
      _kind = null;
    });
    if ((to - from).abs() < 0.05) unawaited(_player.seek(Duration(milliseconds: (from * 1000).round())));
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

  void _describeSel() {
    final sel = _sel;
    if (sel == null) return;
    setState(() {
      _describe = describePrefill(sel.from, sel.to, sel.ids);
      _sel = null;
      _kind = null;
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
    // a re-dub finished: read the new lines and video
    ref.listen(queueProvider.select((q) => q.jobs.where((v) => v.job.id == widget.jobId).firstOrNull?.job.state),
        (prev, next) {
      if (prev != null && prev.isActive && (next == JobState.done || next == JobState.partial)) {
        ref.invalidate(reviewProvider(widget.jobId));
      }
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
            selection: _sel == null ? null : (_sel!.from, _sel!.to),
            onSelect: s.lines.dubbed ? (a, b) => _select(s, media, a, b) : null,
            menu: _sel == null || _kind != null
                ? null
                : QuickMenu(selection: _sel!, onPick: _pick, onClose: _closeQuick, onDescribe: _describeSel),
          );
    final panel = ReviewPanel(
      jobId: widget.jobId,
      state: s,
      current: _current,
      busy: busy,
      onJump: _jump,
      onPlayLine: _playLine,
      atS: () => _player.positionNow.inMilliseconds / 1000,
      describe: _describe,
      onDescribe: (text) => setState(() => _describe = text),
      onDescribeClose: () => setState(() => _describe = null),
      onQuick: _quickLine,
      quickForm: _sel != null && _kind != null
          ? QuickFixForm(
              key: ValueKey('quick-${_kind!}-${_sel!.ids.join(',')}'),
              jobId: widget.jobId,
              kind: _kind!,
              ids: _sel!.ids,
              state: s,
              onDone: _closeQuick,
            )
          : null,
    );

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (busy && job.running) _RedubBanner(view: jv!),
        Expanded(
          child: LayoutBuilder(builder: (context, c) {
            if (c.maxWidth >= ReviewView.sideBySide) {
              final side = (c.maxWidth * 0.38).clamp(380.0, 540.0);
              return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Expanded(child: player),
                const SizedBox(width: 16),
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
            'Re-dubbing your fixes: ${j.statusLabel}',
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

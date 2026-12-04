import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/platform/desktop.dart';
import '../application/queue_controller.dart';

/// One job: preview, title (full path on hover), what is happening in plain words,
/// percent + time left, its controls, and its error with what to do.
class JobTile extends ConsumerWidget {
  const JobTile(this.view, {super.key});

  final JobView view;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final j = view.job;
    final q = ref.read(queueProvider.notifier);
    final theme = MacosTheme.of(context);
    final t = theme.typography;
    final working = j.state.isActive && j.running;
    final canRemove = !j.running && (j.isFinished || j.state == JobState.paused || (j.state == JobState.queued));

    final buttons = <Widget>[
      if (_canStart(j)) _btn(j.state == JobState.failed ? 'Try again' : 'Start', () => q.act(j.id, 'start'), key: Key('start-${j.id}')),
      if (j.state.isActive) _btn('Pause', () => q.act(j.id, 'pause'), key: Key('pause-${j.id}'), secondary: true),
      if (j.state == JobState.paused) _btn('Resume', () => q.act(j.id, 'resume'), key: Key('resume-${j.id}')),
      if (j.state.isActive || j.state == JobState.paused)
        _btn('Cancel', () => q.act(j.id, 'cancel'), key: Key('cancel-${j.id}'), secondary: true),
      if (j.output != null && (j.state == JobState.done || j.state == JobState.partial) && !j.running) ...[
        _btn('Watch & review', () => GoRouter.of(context).go('/review/${j.id}'), key: Key('review-${j.id}')),
        _btn('Show in Finder', () => ref.read(desktopProvider).showInFinder(j.output!),
            key: Key('finder-${j.id}'), secondary: true),
        _btn('Open in another player', () => ref.read(desktopProvider).open(j.output!),
            key: Key('open-${j.id}'), secondary: true),
      ],
      if (canRemove) _btn('Remove', () => q.remove(j.id), key: Key('remove-${j.id}'), secondary: true),
    ];

    return Container(
      key: Key('job-${j.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.brightness.isDark ? const Color(0xFF2A2A2C) : const Color(0xFFF5F5F7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _Thumb(j.id),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: MacosTooltip(
                  message: j.file,
                  child: Text(j.title, key: Key('title-${j.id}'), style: t.headline, overflow: TextOverflow.ellipsis),
                ),
              ),
              const SizedBox(width: 8),
              _StateBadge(j.state),
            ]),
            const SizedBox(height: 4),
            Text(_where(j), key: Key('where-${j.id}'), style: t.caption1),
            if (working || j.state == JobState.paused) ...[
              const SizedBox(height: 6),
              _Progress(view),
            ],
            if (view.warning != null && j.state.isActive)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('⚠︎ ${view.warning}', style: t.caption1.copyWith(color: CupertinoColors.systemOrange)),
              ),
            if (j.error != null && j.state == JobState.failed) _ErrorBox(j.error!, key: Key('error-${j.id}')),
            if (buttons.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 6, children: buttons),
            ],
          ]),
        ),
      ]),
    );
  }

  /// Where the job runs (or ran), in plain words.
  static String _where(Job j) {
    final p = providerName(j.gpuProvider);
    final manual = j.gpuProvider == 'manual';
    return switch (j.state) {
      JobState.done => manual ? 'Dubbed with the notebook' : 'Dubbed on $p',
      JobState.partial => 'Partly dubbed on $p: the rest can be finished later',
      JobState.failed => manual ? 'Stopped' : 'Stopped (was running on $p)',
      JobState.queued => manual ? 'Waiting to start (you will run the notebook)' : 'Waiting to start on $p',
      JobState.paused => manual ? 'Resume continues where it stopped' : 'Resume continues on your $p',
      JobState.waitingGpu when manual => 'Waiting for you: run the notebook, then bring back the results',
      _ => manual ? 'Preparing on this Mac' : 'Running on your $p',
    };
  }

  static bool _canStart(Job j) => switch (j.state) {
        JobState.queued || JobState.waitingGpu || JobState.dubbing => !j.running,
        JobState.failed || JobState.partial => true,
        _ => false,
      };

  static Widget _btn(String label, VoidCallback onPressed, {Key? key, bool secondary = false}) => PushButton(
        key: key,
        controlSize: ControlSize.regular,
        secondary: secondary,
        onPressed: onPressed,
        child: Text(label),
      );
}

/// Stage + percent + time left, with a bar.
class _Progress extends StatelessWidget {
  const _Progress(this.view);

  final JobView view;

  @override
  Widget build(BuildContext context) {
    final j = view.job;
    final t = MacosTheme.of(context).typography;
    final chunk = view.chunk, chunks = view.chunks;
    final pct = j.progressPercent;
    final eta = view.live?.etaS ?? j.etaNow;
    final parts = <String>[
      if (j.state != JobState.paused) j.state.label, // the badge already says Paused
      if (pct != null) '$pct %',
      if (chunks != null && chunks > 1 && chunk != null && j.state == JobState.dubbing) 'part ${(chunk + 1).clamp(1, chunks)} of $chunks',
      if (eta != null && j.running) eta < 60 ? 'less than a minute left' : 'about ${timeLeft(eta)} left',
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (pct != null)
        ProgressBar(key: Key('bar-${j.id}'), value: pct.clamp(0, 100).toDouble())
      else
        const ProgressCircle(radius: 7),
      const SizedBox(height: 4),
      Text(parts.join('  ·  '), key: Key('details-${j.id}'), style: t.caption1),
    ]);
  }
}

String timeLeft(double s) {
  if (s < 90) return '1 min';
  if (s < 3600) return '${(s / 60).round()} min';
  final h = s ~/ 3600, m = ((s % 3600) / 60).round();
  return m == 0 ? '$h h' : '$h h $m min';
}

class _Thumb extends ConsumerWidget {
  const _Thumb(this.jobId);

  final String jobId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final img = ref.watch(thumbnailProvider(jobId)).value;
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Container(
        width: 112,
        height: 63,
        color: const Color(0xFF1C1C1E),
        child: img == null
            ? const Center(child: MacosIcon(CupertinoIcons.film, color: CupertinoColors.systemGrey, size: 22))
            : Image.memory(img, fit: BoxFit.cover, gaplessPlayback: true),
      ),
    );
  }
}

class _StateBadge extends StatelessWidget {
  const _StateBadge(this.state);

  final JobState state;

  @override
  Widget build(BuildContext context) {
    final color = switch (state) {
      JobState.done => CupertinoColors.systemGreen,
      JobState.failed => CupertinoColors.systemRed,
      JobState.paused || JobState.partial => CupertinoColors.systemOrange,
      JobState.queued => CupertinoColors.systemGrey,
      _ => CupertinoColors.systemBlue,
    };
    final label = switch (state) {
      JobState.done => 'Done',
      JobState.failed => 'Failed',
      JobState.paused => 'Paused',
      JobState.partial => 'Partly dubbed',
      JobState.queued => 'Queued',
      JobState.waitingGpu => 'Waiting',
      _ => 'Dubbing',
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(10)),
      child: Text(label, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
    );
  }
}

/// "What happened" + "what to do", as the engine wrote them.
class _ErrorBox extends StatelessWidget {
  const _ErrorBox(this.error, {super.key});

  final ApiError error;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: CupertinoColors.systemRed.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(error.message, style: t.body.copyWith(fontWeight: FontWeight.w600)),
        if (error.action.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text('What to do: ${error.action}', style: t.body),
        ],
      ]),
    );
  }
}

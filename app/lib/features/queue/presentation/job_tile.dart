import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/platform/desktop.dart';
import '../application/queue_controller.dart';

/// One job: name, state, live stage / chunk x/y / ETA, its controls, and its error with the fix.
class JobTile extends ConsumerWidget {
  const JobTile(this.view, {super.key});

  final JobView view;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final j = view.job;
    final q = ref.read(queueProvider.notifier);
    final theme = MacosTheme.of(context);
    final live = view.live;
    final chunk = view.chunk, chunks = view.chunks;
    final hasChunks = chunks != null && chunks > 0 && chunk != null;
    final working = j.state.isActive && j.running;

    final details = <String>[
      if (live?.message != null && working) live!.message!,
      if (hasChunks && (j.state == JobState.dubbing || j.state == JobState.waitingGpu)) 'chunk ${chunk + (chunk < chunks ? 1 : 0)}/$chunks'
      else if (hasChunks && j.state == JobState.done) '$chunks/$chunks chunks',
      if (live?.etaS != null && working) 'about ${_eta(live!.etaS!)} left',
      if (j.gpuProvider != null) 'GPU: ${j.gpuProvider}',
    ];

    final buttons = <Widget>[
      if (_canStart(j)) _btn('Start', () => q.act(j.id, 'start'), key: Key('start-${j.id}')),
      if (j.state.isActive) _btn('Pause', () => q.act(j.id, 'pause'), key: Key('pause-${j.id}'), secondary: true),
      if (j.state == JobState.paused) _btn('Resume', () => q.act(j.id, 'resume'), key: Key('resume-${j.id}')),
      if (j.state.isActive || j.state == JobState.paused)
        _btn('Cancel', () => q.act(j.id, 'cancel'), key: Key('cancel-${j.id}'), secondary: true),
      if (j.output != null && (j.state == JobState.done || j.state == JobState.partial)) ...[
        _btn('Show in Finder', () => ref.read(desktopProvider).showInFinder(j.output!), key: Key('finder-${j.id}')),
        _btn('Open', () => ref.read(desktopProvider).open(j.output!), key: Key('open-${j.id}'), secondary: true),
      ],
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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text(j.name, style: theme.typography.headline, overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(width: 8),
            _StateBadge(j.state, running: j.running),
          ]),
          const SizedBox(height: 6),
          if (working) ...[
            Row(children: [
              if (!hasChunks) const ProgressCircle(radius: 7) else const SizedBox.shrink(),
              if (!hasChunks) const SizedBox(width: 8),
              Expanded(
                child: hasChunks
                    ? ProgressBar(value: (100 * chunk / chunks).clamp(0, 100).toDouble())
                    : Text(j.state.label, style: theme.typography.body),
              ),
            ]),
            const SizedBox(height: 4),
          ],
          if (details.isNotEmpty)
            Text(details.join('  ·  '), key: Key('details-${j.id}'), style: theme.typography.caption1),
          if (view.warning != null && j.state.isActive)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('⚠︎ ${view.warning}', style: theme.typography.caption1.copyWith(color: CupertinoColors.systemOrange)),
            ),
          if (j.error != null && j.state == JobState.failed) _ErrorBox(j.error!, key: Key('error-${j.id}')),
          if (j.output != null && (j.state == JobState.done || j.state == JobState.partial))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(j.output!, style: theme.typography.caption2, overflow: TextOverflow.ellipsis),
            ),
          if (buttons.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 6, children: buttons),
          ],
        ],
      ),
    );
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

  static String _eta(double s) {
    if (s < 90) return '${s.round()} s';
    if (s < 5400) return '${(s / 60).round()} min';
    return '${(s / 3600).toStringAsFixed(1)} h';
  }
}

class _StateBadge extends StatelessWidget {
  const _StateBadge(this.state, {required this.running});

  final JobState state;
  final bool running;

  @override
  Widget build(BuildContext context) {
    final color = switch (state) {
      JobState.done => CupertinoColors.systemGreen,
      JobState.failed => CupertinoColors.systemRed,
      JobState.paused || JobState.partial => CupertinoColors.systemOrange,
      JobState.queued => CupertinoColors.systemGrey,
      _ => CupertinoColors.systemBlue,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(10)),
      child: Text(state.label, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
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

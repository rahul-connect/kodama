import '../../../core/ui/ticking.dart';
import '../../../core/ui/brand.dart';
import '../../../core/ui/near_tooltip.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/platform/words.dart';

import '../../../core/api/models.dart';
import '../../../core/ui/app_alert.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/desktop.dart';
import '../application/queue_controller.dart';
import 'm7e_dialogs.dart';

/// M7d: the pre-flight of a job that has not started dubbing yet, re-read when its state changes. Shown only when
/// not everything fits today ("About 15 of 23 min can be dubbed today; the rest continues automatically after …").
final preflightProvider = FutureProvider.autoDispose.family<Preflight?, (String, JobState)>((ref, key) async {
  final api = ref.watch(engineApiProvider);
  if (api == null) return null;
  try {
    return await api.preflight(key.$1);
  } on ApiError {
    return null;
  }
});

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
    final deleted = j.outputDeleted;
    final cancelled = j.isCancelled;

    final buttons = <Widget>[
      if (_canStart(j))
        _btn(_startLabel(j), () => q.act(j.id, 'start'),
            key: Key('start-${j.id}')),
      if (j.manual != null && !j.running) ...[
        // M8b manual GPU: 1. the notebook of this app version, 2. its job zip, 3. its results back
        _btn('Open the notebook', () => q.openNotebook(ref.read(desktopProvider)), key: Key('manual-notebook-${j.id}')),
        if (j.manual!.exists)
          _btn('Show job zip', () => ref.read(desktopProvider).showInFinder(j.manual!.jobZip),
              key: Key('manual-zip-${j.id}'), secondary: true),
        _btn('Bring back results…', () => _results(ref, j), key: Key('manual-results-${j.id}'), secondary: true),
      ],
      if (j.moveTo == 'colab')
        _btn('Move to Colab', () => q.act(j.id, 'move', gpu: 'colab'), key: Key('move-${j.id}')),
      if (j.redubbing && !j.outputMissing)  // a re-dub of fixes: the dub stays watchable meanwhile
        _btn('Watch & review', () => GoRouter.of(context).go('/review/${j.id}'), key: Key('review-${j.id}')),
      if (j.state.isActive) _btn('Pause', () => q.act(j.id, 'pause'), key: Key('pause-${j.id}'), secondary: true),
      if (j.state == JobState.paused && j.resumeReason == 'disk')
        _btn('Free up space…', () => GoRouter.of(context).go('/settings/storage'), key: Key('free-space-${j.id}')),
      if (j.redubStopped != null && j.state == JobState.done && !j.running)
        _btn('Resume', () => q.act(j.id, 'resume'), key: Key('resume-redub-${j.id}')),
      if (j.llmChoice != null && j.state == JobState.paused)
        _btn('Choose…', () => showLlmChoice(context, ref.read, j), key: Key('choose-model-${j.id}'))
      else if (j.state == JobState.paused)
        _btn('Resume', () => q.act(j.id, 'resume'), key: Key('resume-${j.id}')),
      if (j.state.isActive || j.state == JobState.paused)
        _btn('Cancel', () => q.act(j.id, 'cancel'), key: Key('cancel-${j.id}'), secondary: true),
      if (deleted && !j.running) ...[
        // M8b: in the Trash or gone: nothing to locate
      ] else if (j.outputMissing && !j.running) ...[
        _btn('Locate file…', () => _locate(context, ref, j), key: Key('locate-${j.id}')),
        _btn('Show log', () => showJobLog(context, ref, j), key: Key('log-${j.id}'), secondary: true),
      ] else if (j.output != null && (j.state == JobState.done || j.state == JobState.partial) && !j.running) ...[
        _btn('Watch & review', () => GoRouter.of(context).go('/review/${j.id}'), key: Key('review-${j.id}')),
        _btn('Show in ${PlatformWords.fileManager}', () => ref.read(desktopProvider).showInFinder(j.output!),
            key: Key('finder-${j.id}'), secondary: true),
        _btn('Open in another player', () => ref.read(desktopProvider).open(j.output!),
            key: Key('open-${j.id}'), secondary: true),
      ],
      if (j.state == JobState.failed && !cancelled) ...[
        _btn('What happened?', () => showWhatHappened(context, ref, j), key: Key('explain-${j.id}'), secondary: true),
        _btn('Show log', () => showJobLog(context, ref, j), key: Key('log-${j.id}'), secondary: true),
      ],
      if (canRemove)
        NearTooltip(
          message: 'Remove from Library (the file stays)',
          child: _btn('Remove', () => _remove(context, q, j), key: Key('remove-${j.id}'), secondary: true),
        ),
    ];

    return Container(
      key: Key('job-${j.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Brand.card(context),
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
                  message: j.fileName,
                  child: Text(j.title, key: Key('title-${j.id}'), style: t.headline, overflow: TextOverflow.ellipsis),
                ),
              ),
              const SizedBox(width: 8),
              _StateBadge(j.state,
                  redubbing: j.redubbing && j.state.isActive,
                  waiting: j.isWaiting || j.resumeAt != null || j.waitsForComputer, cancelled: cancelled, missing: j.outputMissing,
                  deleted: deleted),
            ]),
            if (j.redubStopped case final rs? when j.state == JobState.done)
              Text('${rs.text} · Resume continues it', key: Key('redub-stopped-${j.id}'),
                  style: t.caption1.copyWith(color: Brand.grey))
            else if (j.fixesWaiting > 0 && !j.redubbing)
              Text('${j.fixesWaiting} fix${j.fixesWaiting == 1 ? '' : 'es'} waiting',
                  key: Key('fixes-waiting-${j.id}'), style: t.caption1.copyWith(color: Brand.grey)),
            const SizedBox(height: 4),
            if (j.needsChoice && j.llmChoice?.continueAt != null) // v1.0.4: the countdown, every second
              Ticking(builder: (_, now) => Text(_choiceLine(j, now), key: Key('where-${j.id}'), style: t.caption1))
            else
              Text(_where(j), key: Key('where-${j.id}'), style: t.caption1),
            if (j.source?.mode == 'transcribed' || j.source?.mode == 'translated')
              Text(_sourceText(j.source!), key: Key('source-${j.id}'), style: t.caption1),
            if (working || (j.state == JobState.paused && j.resumeAt == null && !j.waitsForComputer)) ...[
              const SizedBox(height: 6),
              _Progress(view),
            ],
            if (_preflightFor(j))
              ...switch (ref.watch(preflightProvider((j.id, j.state))).value) {
                Preflight(limited: true) && final pf => [
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        MacosIcon(CupertinoIcons.clock, size: 13, color: Brand.grey),
                        const SizedBox(width: 5),
                        Expanded(child: Text(pf.summary, key: Key('preflight-${j.id}'), style: t.caption1)),
                      ]),
                    ),
                  ],
                _ => const <Widget>[],
              },
            if (j.notice != null && j.state.isActive)
              NoticeLine(j.notice!, id: j.id)
            else if (view.warning != null && j.state.isActive)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('⚠︎ ${view.warning}', style: t.caption1.copyWith(color: Brand.warningText)),
              ),
            if (j.outputMissing)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: WarningLine(
                    deleted
                        ? 'The dubbed video was deleted. Remove takes it off the Library.'
                        : j.output == null
                        ? 'The dubbed video was not saved. Show log says why; Try again or Locate file… if you have it.'
                        : 'The dubbed video is no longer where it was saved (moved or deleted). Locate file… finds it again.',
                    key: Key('missing-${j.id}')),
              ),
            if (j.error != null && j.state == JobState.failed && !cancelled) _ErrorBox(j.error!, key: Key('error-${j.id}')),
            if (buttons.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 6, children: buttons),
            ],
          ]),
        ),
      ]),
    );
  }

  /// v1.0.4: "Waiting for your choice: … Continuing with GPT-OSS 120B on Groq in 4:32" (Choose… is next to it).
  static String _choiceLine(Job j, DateTime now) =>
      'Waiting for your choice: ${j.llmChoice!.why}. ${countdownText(j.llmChoice, now: now)}';

  /// Where the job runs (or ran), in plain words.
  static String _where(Job j) {
    if (j.subtitlesOnly) {
      return switch (j.state) {
        JobState.done => 'English subtitles added (no dub)',
        JobState.failed => 'Stopped',
        JobState.queued => 'Waiting to start: English subtitles only, on ${PlatformWords.thisComputer}',
        _ => 'Making English subtitles on ${PlatformWords.thisComputer} (no dub, no GPU)',
      };
    }
    final p = providerName(j.gpuProvider);
    final manual = j.gpuProvider == 'manual';
    if (j.isCancelled) return 'You cancelled this dub';
    if (j.resumeAt != null && j.state == JobState.paused && (j.resumeReason ?? '').startsWith('llm_')) {
      // M7e: the best language model isn't available for the script
      return j.llmChoice != null
          ? 'Waiting for your choice: ${j.llmChoice!.why}. Continues by itself ${atWhen(j.resumeAt!)}.'
          : 'Waiting for the best language model. Continues by itself ${atWhen(j.resumeAt!)}.';
    }
    if (j.resumeAt != null && (j.state == JobState.paused || j.state == JobState.partial)) {
      final when = whenText(j.resumeAt!);
      final what = j.resumeReason == 'llm' ? 'the language model\'s daily limit' : 'the $p quota';
      return j.state == JobState.partial
          ? 'Partly dubbed (watch what is done): the rest continues by itself after $when, when $what resets'
          : 'Waiting for $what to reset: continues by itself after $when';
    }
    if (j.state == JobState.paused) {
      // M8c: waits for something on this computer, or was stopped with Kodama (crash, power cut, restart)
      switch (j.resumeReason) {
        case 'internet':
          return 'Waiting for internet…: continues by itself when the connection is back';
        case 'disk':
          return diskText(j);
        case 'battery':
          return 'Paused: the battery is low. Continues by itself when ${PlatformWords.yourComputer} is charging';
        case 'restart':
          return 'Paused: Kodama was stopped while this job was working. Resume continues from the last finished step';
      }
    }
    return switch (j.state) {
      JobState.done => manual ? 'Dubbed with the notebook' : 'Dubbed on $p',
      JobState.partial => 'Partly dubbed on $p: the rest can be finished later',
      JobState.failed => manual ? 'Stopped' : 'Stopped (was running on $p)',
      JobState.queued => manual ? 'Waiting to start (you will run the notebook)' : 'Waiting to start on $p',
      JobState.paused => manual ? 'Resume continues where it stopped' : 'Resume continues on your $p',
      JobState.waitingGpu when manual => (j.manual?.inDrive ?? false)
          ? 'Waiting for you: open the notebook in Colab and run it (the job zip is in My Drive/anime-dub), '
              'then bring back the results'
          : 'Waiting for you: open the notebook in Colab, run it and upload the job zip, then bring back the results',
      // local steps say so; only the job holding the GPU says where it runs; a queued one when it starts
      JobState.preparing => 'Preparing on ${PlatformWords.thisComputer}',
      JobState.assembling || JobState.evaluating => 'Finishing on ${PlatformWords.thisComputer}',
      JobState.waitingGpu when j.queue != null => j.queue!.whereText,
      JobState.waitingGpu => 'Getting a GPU on $p',
      _ => manual ? 'Preparing on ${PlatformWords.thisComputer}' : 'Running on your $p',
    };
  }

  /// Where the English came from when the video had no English subtitles.
  static String _sourceText(JobSource s) => s.mode == 'transcribed'
      ? 'English made from the speech: the quality may be lower than with subtitles'
      : 'English translated from the video\'s own subtitles';

  /// The pre-flight is worth showing before the GPU starts (not for subtitles only or a waiting quota).
  static bool _preflightFor(Job j) =>
      !j.subtitlesOnly && j.resumeAt == null && (j.state == JobState.queued || j.state == JobState.preparing);

  /// M8b manual GPU: the `…_results.zip` the notebook saved; the job assembles from it.
  static Future<void> _results(WidgetRef ref, Job j) async {
    final f = await ref.read(desktopProvider).pickResults();
    if (f != null) await ref.read(queueProvider.notifier).importResults(j.id, f);
  }

  /// "Locate file…": the user points at the moved video; the engine checks it and the job follows it.
  static Future<void> _remove(BuildContext context, Queue q, Job j) async {
    // a job with fixes waiting asks first ("3 fixes waiting will be lost.")
    if (j.fixesWaiting > 0) {
      final n = j.fixesWaiting;
      final ok = await showMacosAlertDialog<bool>(
        context: context,
        builder: (ctx) => AppAlertDialog(
          appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
          title: Text('Remove ${j.title}?'),
          message: Text('$n fix${n == 1 ? '' : 'es'} waiting will be lost. The video file stays.',
              key: Key('remove-warning-${j.id}')),
          primaryButton: PushButton(
            key: Key('confirm-remove-${j.id}'),
            controlSize: ControlSize.large,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Remove'),
          ),
          secondaryButton: PushButton(
            key: Key('cancel-remove-${j.id}'),
            controlSize: ControlSize.large,
            secondary: true,
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
        ),
      );
      if (ok != true) return;
    }
    await q.remove(j.id);
  }

  static Future<void> _locate(BuildContext context, WidgetRef ref, Job j) async {
    final f = await ref.read(desktopProvider).pickDub();
    if (f == null) return;
    await ref.read(queueProvider.notifier).locate(j.id, f);
  }

  /// M8b: "Start" only for a job that has not started (queued, nothing running it); a paused job has Resume, a
  /// failed one Try again / Start again, a partly dubbed one "Dub the rest". A job that runs or waits (for the GPU,
  /// a re-attach, a quota reset) never shows Start: only Pause / Cancel.
  static bool _canStart(Job j) => switch (j.state) {
        JobState.queued => !j.running && !j.isWaiting && j.resumeAt == null,
        JobState.failed => !j.running,
        JobState.partial => !j.running && j.resumeAt == null,
        _ => false,
      };

  static String _startLabel(Job j) => switch (j.state) {
        JobState.failed when j.isCancelled => 'Start again',
        JobState.failed => 'Try again',
        JobState.partial => 'Dub the rest',
        _ => 'Start',
      };

  static Widget _btn(String label, VoidCallback onPressed, {Key? key, bool secondary = false}) => AppButton(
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
      if (j.state != JobState.paused) j.statusLabel, // the badge already says Paused
      if (j.activity != null) j.activity!.text, // M8c: "Uploading part 2 of 9"
      if (pct != null) '$pct %',
      if (chunks != null && chunks > 1 && chunk != null && j.state == JobState.dubbing && !j.isWaiting) 'part ${(chunk + 1).clamp(1, chunks)} of $chunks',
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
            ? Center(child: MacosIcon(CupertinoIcons.film, color: Brand.grey, size: 22))
            : Image.memory(img, fit: BoxFit.cover, gaplessPlayback: true),
      ),
    );
  }
}

class _StateBadge extends StatelessWidget {
  const _StateBadge(this.state,
      {this.waiting = false, this.cancelled = false, this.missing = false, this.deleted = false, this.redubbing = false});

  final JobState state;
  final bool waiting, cancelled, missing, deleted, redubbing;

  @override
  Widget build(BuildContext context) {
    // Colour rules: blue = working (Dubbing, Waiting), grey = done / nothing to report, orange = warning,
    // red = failed. Vermilion is the brand's only (never a state).
    final color = switch (state) {
      _ when cancelled => Brand.grey,
      _ when deleted => Brand.grey,
      _ when missing => Brand.warning,
      _ when redubbing => Brand.working,
      JobState.done => Brand.grey,
      JobState.failed => Brand.error,
      JobState.paused when waiting => Brand.working, // M7d: waits for a quota reset by itself
      JobState.paused || JobState.queued => Brand.grey,
      JobState.partial => Brand.warning,
      _ => Brand.working,
    };
    final label = switch (state) {
      _ when cancelled => 'Cancelled',
      _ when deleted => 'Video deleted',
      _ when missing => 'File missing',
      _ when redubbing => 'Re-dubbing',
      _ when waiting && state.isActive => 'Waiting',
      JobState.done => 'Done',
      JobState.failed => 'Failed',
      JobState.paused when waiting => 'Waiting',
      JobState.paused => 'Paused',
      JobState.partial => 'Partly dubbed',
      JobState.queued => 'Queued',
      JobState.waitingGpu => 'Waiting',
      _ => 'Dubbing',
    };
    final failed = state == JobState.failed && !cancelled; // never colour alone: an icon and the word too
    return Container(
      key: const Key('state-badge'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(10)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (failed) ...[
          MacosIcon(CupertinoIcons.exclamationmark_triangle_fill, color: color, size: 11),
          const SizedBox(width: 3),
        ],
        Text(label, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
      ]),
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
    return ErrorPanel(
      message: error.message,
      action: error.action,
      children: [
        _ShortText(error.message, id: 'error', style: t.body.copyWith(fontWeight: FontWeight.w600),
            more: error.details),
      ],
    );
  }
}

/// The first sentence of a long engine message; the rest behind "Details".
String shortLine(String s, {int max = 90}) {
  if (s.length <= max) return s;
  final m = RegExp(r'^(.{20,}?[.!?])(\s|$)').firstMatch(s);
  final first = m?.group(1) ?? s;
  return first.length <= max + 30 ? first : '${s.substring(0, max).trimRight()}…';
}

class _ShortText extends StatefulWidget {
  const _ShortText(this.text, {required this.id, this.style, this.more});

  final String text;
  final String id;
  final TextStyle? style;

  /// M8b: the technical words of an error, only behind "Details".
  final String? more;

  @override
  State<_ShortText> createState() => _ShortTextState();
}

class _ShortTextState extends State<_ShortText> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final short = shortLine(widget.text);
    final more = widget.more;
    if (short == widget.text && more == null) return Text(widget.text, style: widget.style);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(_open ? widget.text : short, style: widget.style),
      if (_open && more != null)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: SelectableText(more, key: Key('${widget.id}-technical'),
              style: MacosTheme.of(context).typography.caption1.copyWith(fontFamily: 'Menlo')),
        ),
      _DetailsLink(open: _open, onTap: () => setState(() => _open = !_open), key: Key('${widget.id}-details')),
    ]);
  }
}

class _DetailsLink extends StatelessWidget {
  const _DetailsLink({super.key, required this.open, required this.onTap});

  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(open ? 'Hide details' : 'Details',
              style: MacosTheme.of(context).typography.caption1.copyWith(color: Brand.strong(context), decoration: TextDecoration.underline)),
        ),
      );
}

/// A job's notice: one short line; the provider's full text behind "Details".
class NoticeLine extends StatefulWidget {
  const NoticeLine(this.notice, {super.key, required this.id});

  final JobNotice notice;
  final String id;

  @override
  State<NoticeLine> createState() => _NoticeLineState();
}

class _NoticeLineState extends State<NoticeLine> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final d = widget.notice.details;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
          Text(shortLine(widget.notice.message), key: Key('notice-${widget.id}'), style: t.caption1),
          if (d != null && d.isNotEmpty)
            _DetailsLink(open: _open, onTap: () => setState(() => _open = !_open), key: Key('notice-details-${widget.id}')),
        ]),
        if (_open && d != null) Text(d, key: Key('notice-text-${widget.id}'), style: t.caption1),
      ]),
    );
  }
}

/// "Show log": the job's step log, for when the plain message is not enough (or to send to a developer).
Future<void> showJobLog(BuildContext context, WidgetRef ref, Job j) async {
  final api = ref.read(engineApiProvider);
  String text;
  try {
    text = api == null ? 'The engine is not running.' : await api.jobLog(j.id);
  } on ApiError catch (e) {
    text = '${e.message} ${e.action}';
  }
  if (text.trim().isEmpty) text = 'Nothing was logged for this video yet.';
  if (!context.mounted) return;
  await showMacosSheet<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => MacosSheet(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Log · ${j.title}', style: MacosTheme.of(ctx).typography.title2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 10),
          Expanded(
            child: SingleChildScrollView(
              reverse: true, // the end (where it stopped) first
              child: SelectableText(text,
                  key: const Key('log-text'),
                  style: const TextStyle(fontFamily: 'Menlo', fontSize: 11, height: 1.35)),
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: AppButton(
              key: const Key('log-close'),
              controlSize: ControlSize.large,
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Close'),
            ),
          ),
        ]),
      ),
    ),
  );
}

/// "Paused: needs about 3 GB more free space." (the engine resumes by itself with room to spare).
String diskText(Job j) => j.diskNeedGb != null
    ? 'Paused: needs about ${j.diskNeedGb} GB more free space.'
    : 'Paused: the disk is almost full. Continues by itself when there is room again';

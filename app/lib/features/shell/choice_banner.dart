import 'package:flutter/cupertino.dart';
import 'package:kodama/core/ui/brand.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/api/models.dart';
import '../../core/ui/app_button.dart';
import '../../core/ui/ticking.dart';
import '../queue/application/queue_controller.dart';
import '../queue/presentation/m7e_dialogs.dart';
import '../../core/engine/engine_providers.dart';

/// "Waiting for your choice: Google Gemini's free daily limit is used up. Continuing with GPT-OSS 120B on Groq in
/// 4:32." (v1.0.4; without a next model: "Continues by itself at 13:30.")
String choiceText(Job j, {DateTime? now}) => [
      'Waiting for your choice: ${j.llmChoice?.why ?? 'the best language model isn\'t available'}.',
      if (countdownText(j.llmChoice, now: now) case final c?)
        '$c.'
      else if (j.resumeAt != null)
        'Continues by itself ${atWhen(j.resumeAt!)}.',
    ].join(' ');

/// One sentence for several videos: "5 videos are waiting: Google Gemini's free daily limit is used up, resets
/// tomorrow 13:30".
String batchChoiceText(List<Job> jobs, {DateTime? now}) {
  final c = jobs.first.llmChoice;
  final at = [for (final j in jobs) if (j.resumeAt != null) j.resumeAt!]..sort();
  // v1.0.4: the first one to continue by itself
  final soonest = ([for (final j in jobs) if (j.llmChoice?.continueAt != null) j.llmChoice!]
        ..sort((a, b) => a.continueAt!.compareTo(b.continueAt!)))
      .firstOrNull;
  final count = countdownText(soonest, now: now);
  return '${jobs.length} videos are waiting: ${c?.why ?? 'the best language model isn\'t available'}'
      '${count != null ? '. $count' : at.isEmpty ? '' : ', resets ${whenText(at.first)}'}';
}

/// Answer every waiting job with the same choice (the engine is asked once per job).
Future<void> answerAll(Reader read, List<Job> jobs, String choice, {String? provider}) async {
  final api = read(engineApiProvider);
  if (api == null) return;
  for (final j in jobs) {
    try {
      read(queueProvider.notifier).answered(await api.llmChoice(j.id, choice, provider: provider));
    } on ApiError {
      // that job moved on meanwhile
    }
  }
  await read(queueProvider.notifier).refresh();
}

/// The orange question with Choose… (Watch & review's progress banner, the top of every other screen).
class ChoiceBanner extends ConsumerWidget {
  const ChoiceBanner(this.job, {super.key, this.withTitle = false});

  final Job job;

  /// Other screens name the video it is about.
  final bool withTitle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    return _Frame(
      key: Key('choice-banner-${job.id}'),
      children: [
        Expanded(
          child: Ticking(
            builder: (_, now) => Text(
                withTitle ? '${job.title}: ${choiceText(job, now: now)}' : choiceText(job, now: now),
                key: Key('choice-text-${job.id}'),
                style: t.body),
          ),
        ),
        const SizedBox(width: 8),
        AppButton(
          key: Key('choice-open-${job.id}'),
          controlSize: ControlSize.regular,
          onPressed: () => showLlmChoice(context, ref.read, job),
          child: const Text('Choose…'),
        ),
      ],
    );
  }
}

class _Frame extends StatelessWidget {
  const _Frame({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
        decoration: BoxDecoration(
          color: Brand.warning.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: Brand.warning.withValues(alpha: 0.45)),
        ),
        child: Row(children: [
          MacosIcon(CupertinoIcons.exclamationmark_triangle_fill, size: 14, color: Brand.warning),
          const SizedBox(width: 8),
          ...children,
        ]),
      );
}

/// Every screen but Watch & review of that job (which asks in its own progress banner). One video: its banner.
/// Several: ONE banner and one question for the batch — Continue all with the next model / Wait / Choose per video.
class NeedsChoiceBanners extends ConsumerStatefulWidget {
  const NeedsChoiceBanners({super.key, required this.location});

  final String location;

  @override
  ConsumerState<NeedsChoiceBanners> createState() => _NeedsChoiceBannersState();
}

class _NeedsChoiceBannersState extends ConsumerState<NeedsChoiceBanners> {
  bool _perVideo = false;

  @override
  Widget build(BuildContext context) {
    final jobs = ref.watch(queueProvider.select((q) => [for (final v in q.jobs) if (v.job.needsChoice) v.job]));
    final shown = [for (final j in jobs) if (widget.location != '/review/${j.id}') j];
    if (shown.isEmpty) return const SizedBox.shrink();
    final t = MacosTheme.of(context).typography;
    final next = shown.first.llmChoice?.next;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      child: Column(children: [
        if (shown.length == 1)
          ChoiceBanner(shown.single, withTitle: true)
        else ...[
          _Frame(key: const Key('choice-batch'), children: [
            Expanded(
              child: Ticking(
                builder: (_, now) =>
                    Text(batchChoiceText(shown, now: now), key: const Key('choice-batch-text'), style: t.body),
              ),
            ),
            const SizedBox(width: 8),
            Wrap(spacing: 6, runSpacing: 4, children: [
              if (next != null)
                AppButton(
                  key: const Key('choice-all-continue'),
                  controlSize: ControlSize.regular,
                  onPressed: () => answerAll(ref.read, shown, 'continue'),
                  child: Text('Continue all with ${modelName(next.label)}'),
                ),
              AppButton(
                key: const Key('choice-all-wait'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => answerAll(ref.read, shown, 'wait'),
                child: const Text('Wait'),
              ),
              AppButton(
                key: const Key('choice-per-video'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => setState(() => _perVideo = !_perVideo),
                child: Text(_perVideo ? 'Hide videos' : 'Choose per video'),
              ),
            ]),
          ]),
          if (_perVideo)
            for (final j in shown) ChoiceBanner(j, withTitle: true),
        ],
      ]),
    );
  }
}

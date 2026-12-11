import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/api/models.dart';
import '../../core/ui/app_button.dart';
import '../queue/application/queue_controller.dart';
import '../queue/presentation/m7e_dialogs.dart';

/// "Waiting for your choice: the best language model is busy. Continues by itself at 13:30."
String choiceText(Job j) => [
      'Waiting for your choice: the best language model is busy.',
      if (j.resumeAt != null) 'Continues by itself ${atWhen(j.resumeAt!)}.',
    ].join(' ');

/// The orange question with Choose… (Watch & review's progress banner, the top of every other screen).
class ChoiceBanner extends ConsumerWidget {
  const ChoiceBanner(this.job, {super.key, this.withTitle = false});

  final Job job;

  /// Other screens name the video it is about.
  final bool withTitle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    return Container(
      key: Key('choice-banner-${job.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
      decoration: BoxDecoration(
        color: CupertinoColors.systemOrange.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: CupertinoColors.systemOrange.withValues(alpha: 0.45)),
      ),
      child: Row(children: [
        const MacosIcon(CupertinoIcons.exclamationmark_triangle_fill, size: 14, color: CupertinoColors.systemOrange),
        const SizedBox(width: 8),
        Expanded(
          child: Text(withTitle ? '${job.title}: ${choiceText(job)}' : choiceText(job),
              key: Key('choice-text-${job.id}'), style: t.body),
        ),
        const SizedBox(width: 8),
        AppButton(
          key: Key('choice-open-${job.id}'),
          controlSize: ControlSize.regular,
          onPressed: () => showLlmChoice(context, ref.read, job),
          child: const Text('Choose…'),
        ),
      ]),
    );
  }
}

/// Every screen but Watch & review of that job (which asks in its own progress banner): one banner per job that
/// waits for the user's choice.
class NeedsChoiceBanners extends ConsumerWidget {
  const NeedsChoiceBanners({super.key, required this.location});

  final String location;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(queueProvider.select((q) => [for (final v in q.jobs) if (v.job.needsChoice) v.job]));
    final shown = [for (final j in jobs) if (location != '/review/${j.id}') j];
    if (shown.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      child: Column(children: [for (final j in shown) ChoiceBanner(j, withTitle: true)]),
    );
  }
}

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../application/queue_controller.dart';

/// M7e "Ask me": the best language model isn't available for the script. Continue with the next model, wait for
/// the best one, or use another set-up provider (docs/API.md `POST /v1/jobs/{id}/llm-choice`).
Future<void> showLlmChoice(BuildContext context, WidgetRef ref, Job j) async {
  final c = j.llmChoice;
  if (c == null) return;
  final api = ref.read(engineApiProvider);
  Future<void> pick(BuildContext ctx, String choice, {String? provider}) async {
    Navigator.of(ctx).pop();
    if (api == null) return;
    try {
      await api.llmChoice(j.id, choice, provider: provider);
    } on ApiError {
      // the job moved on meanwhile (e.g. continued by itself): the list shows it
    }
    await ref.read(queueProvider.notifier).refresh();
  }

  String grade(String? g) => g == null ? '' : ' (${gradeLabel(g)})';
  await showMacosSheet<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      final t = MacosTheme.of(ctx).typography;
      return MacosSheet(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: SingleChildScrollView(
            child: Column(
              key: const Key('llm-choice'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text("The best language model isn't available", style: t.title2),
                const SizedBox(height: 8),
                Text(
                  '${c.best} writes the best dub scripts, but it is busy or out of free requests right now. '
                  'Lines written by another model can be improved later.',
                  style: t.body,
                ),
                const SizedBox(height: 16),
                AppButton(
                  key: const Key('choice-continue'),
                  controlSize: ControlSize.large,
                  onPressed: () => pick(ctx, 'continue'),
                  child: Text('Continue with ${c.next.label}${grade(c.next.grade)}'),
                ),
                const SizedBox(height: 8),
                if (c.resetAt != null)
                  AppButton(
                    key: const Key('choice-wait'),
                    controlSize: ControlSize.large,
                    secondary: true,
                    onPressed: () => pick(ctx, 'wait'),
                    child: Text('Wait until ${whenText(c.resetAt!)}'),
                  ),
                for (final o in c.others) ...[
                  const SizedBox(height: 8),
                  AppButton(
                    key: Key('choice-provider-${o.provider}'),
                    controlSize: ControlSize.large,
                    secondary: true,
                    onPressed: () => pick(ctx, 'provider', provider: o.provider),
                    child: Text('Use ${o.label}${grade(o.grade)}'),
                  ),
                ],
                const SizedBox(height: 14),
                Text(
                  'Settings → AI services can make this choice for every dub ("When the best model isn\'t available").',
                  style: t.caption1.copyWith(color: CupertinoColors.systemGrey),
                ),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextBtn(
                    key: const Key('choice-later'),
                    onPressed: () => Navigator.of(ctx).pop(),
                    label: 'Decide later',
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

/// M7e "What happened?": a failed job explained in plain words with next steps. The engine sends only scrubbed log
/// lines (no keys, tokens, emails or file paths) to the language model; without one it shows the plain message.
Future<void> showWhatHappened(BuildContext context, WidgetRef ref, Job j) async {
  final api = ref.read(engineApiProvider);
  await showMacosSheet<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => MacosSheet(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: _Explain(
          job: j,
          load: api == null
              ? Future.value(Explained(explanation: j.error?.message ?? 'The engine is not running.'))
              : api.explain(j.id),
        ),
      ),
    ),
  );
}

class _Explain extends StatefulWidget {
  const _Explain({required this.job, required this.load});

  final Job job;
  final Future<Explained> load;

  @override
  State<_Explain> createState() => _ExplainState();
}

class _ExplainState extends State<_Explain> {
  bool _sent = false;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final j = widget.job;
    return FutureBuilder<Explained>(
      future: widget.load,
      builder: (context, snap) {
        final e = snap.data ??
            (snap.hasError
                ? Explained(explanation: j.error?.message ?? 'The dub stopped.', steps: [?j.error?.action])
                : null);
        return Column(
          key: const Key('explain'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('What happened?', style: t.title2),
            Text(j.title, style: t.caption1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 12),
            Expanded(
              child: SingleChildScrollView(
                child: e == null
                    ? Row(children: [
                        const ProgressCircle(radius: 8),
                        const SizedBox(width: 10),
                        Text('Reading the log…', style: t.body),
                      ])
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(e.explanation, key: const Key('explain-text'), style: t.body),
                          if (e.steps.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            Text('What to do', style: t.headline),
                            const SizedBox(height: 4),
                            for (final (i, s) in e.steps.indexed)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 3),
                                child: Text('${i + 1}. $s', key: Key('explain-step-$i'), style: t.body),
                              ),
                          ],
                          const SizedBox(height: 12),
                          Text(
                            e.fromLlm
                                ? 'Explained by your language model from the log, with keys, emails and file '
                                    'paths removed.'
                                : 'No language model could explain it, so this is the plain message.',
                            key: const Key('explain-source'),
                            style: t.caption1.copyWith(color: CupertinoColors.systemGrey),
                          ),
                          if (e.sent.isNotEmpty) ...[
                            TextBtn(
                              key: const Key('explain-sent'),
                              onPressed: () => setState(() => _sent = !_sent),
                              label: _sent ? 'Hide what was sent' : 'What was sent',
                            ),
                            if (_sent)
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: Brand.card(context),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: MacosTheme.of(context).dividerColor),
                                ),
                                child: SelectableText(
                                  e.sent.join('\n'),
                                  key: const Key('explain-sent-text'),
                                  style: const TextStyle(fontFamily: 'Menlo', fontSize: 11, height: 1.35),
                                ),
                              ),
                          ],
                        ],
                      ),
              ),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                key: const Key('explain-close'),
                controlSize: ControlSize.large,
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Close'),
              ),
            ),
          ],
        );
      },
    );
  }
}

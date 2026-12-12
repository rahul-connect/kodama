import '../../../core/ui/ticking.dart';
import 'package:flutter/cupertino.dart';
import 'package:kodama/core/ui/tick_box.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../application/queue_controller.dart';

/// Reads providers from a widget or from a controller (`ref.read` of a WidgetRef or a Ref).
typedef Reader = T Function<T>(ProviderListenable<T> provider);

/// M7e "Ask me": the best language model isn't available for the script. Continue with the next model, wait for
/// the best one, or use another set-up provider (docs/API.md `POST /v1/jobs/{id}/llm-choice`). A small sheet sized
/// to its content; models by their friendly names. The answer clears the question everywhere at once.
Future<void> showLlmChoice(BuildContext context, Reader read, Job j) async {
  final c = j.llmChoice;
  if (c == null) return;
  final api = read(engineApiProvider);
  // other videos waiting for the same question: "Apply to all waiting videos"
  final others = [
    for (final v in read(queueProvider).jobs)
      if (v.job.needsChoice && v.job.id != j.id) v.job,
  ];
  var all = false;
  Future<void> pick(BuildContext ctx, String choice, {String? provider}) async {
    Navigator.of(ctx).pop();
    if (api == null) return;
    for (final job in [j, if (all) ...others]) {
      try {
        read(queueProvider.notifier).answered(await api.llmChoice(job.id, choice, provider: provider));
      } on ApiError {
        // the job moved on meanwhile (e.g. continued by itself): the list shows it
      }
    }
    await read(queueProvider.notifier).refresh();
  }

  String grade(String? g) => g == null || gradeLabel(g).isEmpty ? '' : ' (${gradeLabel(g)})';
  await showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: const Color(0x55000000),
    pageBuilder: (ctx, _, _) {
      final theme = MacosTheme.of(ctx);
      final t = theme.typography;
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Container(
            key: const Key('llm-choice'),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: theme.brightness.isDark ? Brand.darkCard : theme.canvasColor, // raised on dark
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: theme.dividerColor),
              boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 24, offset: Offset(0, 8))],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(_capital(c.why), key: const Key('choice-title'), style: t.title3),
                const SizedBox(height: 6),
                Text(
                  '${modelName(c.best)} writes the best dub scripts. '
                  'Lines written by another model can be improved later.',
                  style: t.body,
                ),
                if (c.continueAt != null) ...[
                  // v1.0.4: nobody chooses → the job goes on by itself
                  const SizedBox(height: 8),
                  Ticking(
                    builder: (_, now) => Text(
                      'If you don\'t choose: ${countdownText(c, now: now)}.',
                      key: const Key('choice-countdown'),
                      style: t.body.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
                if (others.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  StatefulBuilder(
                    builder: (ctx, set) => TickBox(
                      key: const Key('choice-apply-all'),
                      value: all,
                      onChanged: (v) => set(() => all = v),
                      label: Text('Apply to all waiting videos (${others.length + 1})', style: t.body),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                AppButton(
                  key: const Key('choice-continue'),
                  controlSize: ControlSize.regular,
                  onPressed: () => pick(ctx, 'continue'),
                  child: Text('Continue with ${modelName(c.next.label)}${grade(c.next.grade)}'),
                ),
                if (c.resetAt != null) ...[
                  const SizedBox(height: 6),
                  AppButton(
                    key: const Key('choice-wait'),
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: () => pick(ctx, 'wait'),
                    child: Text('Wait for ${modelName(c.best)} until ${whenText(c.resetAt!)}'),
                  ),
                ],
                for (final o in c.others) ...[
                  const SizedBox(height: 6),
                  AppButton(
                    key: Key('choice-provider-${o.provider}'),
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: () => pick(ctx, 'provider', provider: o.provider),
                    child: Text('Use ${modelName(o.label)}${grade(o.grade)}'),
                  ),
                ],
                const SizedBox(height: 12),
                Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Expanded(
                    child: Text(
                      'Settings → AI services can decide this for every dub.',
                      style: t.caption1.copyWith(color: Brand.grey),
                    ),
                  ),
                  TextBtn(
                    key: const Key('choice-later'),
                    onPressed: () => Navigator.of(ctx).pop(),
                    label: 'Decide later',
                  ),
                ]),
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
                            style: t.caption1.copyWith(color: Brand.grey),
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

String _capital(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

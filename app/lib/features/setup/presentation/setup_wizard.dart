import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/platform/words.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/hardware.dart';
import '../../../core/platform/recommend.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/brand.dart';
import '../../settings/data/keys_store.dart';
import '../../settings/presentation/llm_section.dart';
import '../../settings/presentation/local_gpu_panel.dart';
import '../../settings/presentation/provider_widgets.dart';
import '../../shell/engine_banner.dart';
import 'runtime_install.dart' show hardwareProvider;

/// `GET /v1/system`, read once per wizard run.
final systemInfoProvider = FutureProvider.autoDispose<SystemInfo?>((ref) async {
  final api = ref.watch(engineApiProvider);
  return api?.system();
});

/// What each way of dubbing needs, in plain words (PRODUCT_SPEC §5.1).
class Plan {
  const Plan(this.id, this.title, this.summary, this.needs);

  final String id;
  final String title;
  final String summary;
  final List<String> needs;
}

const plans = [
  Plan('colab', 'Google Colab', 'Voices are made on a free or paid GPU in your Google account. Fully automatic.', [
    'A Google account',
    'Colab compute units (a short clip uses about 0.2; a 23-min episode about 1.5)',
    'Signing in once (next step)',
  ]),
  Plan('kaggle', 'Kaggle', 'Voices are made on Kaggle\'s free GPU (about 30 hours a week). Automatic.', [
    'A Kaggle account with a verified phone number',
    'A Kaggle API token (next step)',
  ]),
  Plan('manual', 'Manual', 'You run a notebook yourself and bring back the results. Always works.', [
    'A Google account (Colab in the browser)',
    'A few clicks per video',
  ]),
];

/// M7d "This computer": only built when the hardware check passed ([l].ok).
Plan localPlan(LocalGpu l) => Plan(
  'local',
  l.kind == 'cuda' ? 'This PC' : 'This Mac',
  l.kind == 'cuda'
      ? 'Voices are made on your ${l.name ?? 'NVIDIA card'}: no waiting for a cloud GPU, no quota.'
      : 'Voices are made on this Mac itself. Experimental and slow: a dub takes several times longer than on Colab.',
  ['A one-time download of about ${l.downloadGb.toStringAsFixed(0)} GB (asked first)', 'Nothing else'],
);

/// First run (and Settings → Run setup again): scan → plan → keys and sign-in → check.
class SetupWizard extends ConsumerStatefulWidget {
  const SetupWizard({super.key});

  @override
  ConsumerState<SetupWizard> createState() => _SetupWizardState();
}

class _SetupWizardState extends ConsumerState<SetupWizard> {
  int _step = 0;
  final _keys = {for (final n in KeysStore.names) n: TextEditingController()};
  String _llmPlan = 'free';
  bool _checking = false;
  bool _defaultsApplied = false;

  static final titles = [Platform.isWindows ? 'Your PC' : 'Your Mac', 'How to dub', 'Keys and sign-in', 'Check'];

  @override
  void dispose() {
    for (final c in _keys.values) {
      c.dispose();
    }
    super.dispose();
  }

  String get _gpu => ref.read(prefsProvider).gpu;

  Future<void> _next() async {
    if (_step == 2 && !await saveKeys(ref, _keys, context: context)) return;
    setState(() => _step = (_step + 1).clamp(0, titles.length - 1));
    if (_step == 1) await _applyDefaults();
    if (_step == 3) await _check();
  }

  /// M7d: on the first run, start from what suits this computer (GPU order, language-model choice). Once per
  /// wizard run, never over choices from an earlier setup ("Run setup again" keeps them).
  Future<void> _applyDefaults() async {
    if (_defaultsApplied || ref.read(prefsProvider).setupDone) return;
    final sys = ref.read(systemInfoProvider).value ?? await ref.read(systemInfoProvider.future);
    if (sys == null || !mounted) return;
    _defaultsApplied = true;
    final rec = recommend(sys);
    await ref.read(prefsProvider.notifier).setGpuOrder(rec.gpuOrder);
    await _chooseLlm(rec.llmPlan);
  }

  /// M7d: the kind of language model the user wants → the providers in use, in a sensible order.
  Future<void> _chooseLlm(String plan) async {
    setState(() => _llmPlan = plan);
    final order = switch (plan) {
      'keys' => const ['openai', 'anthropic', 'openrouter', 'gemini', 'groq'],
      'local' => const ['custom', 'gemini', 'groq'],
      _ => const ['gemini', 'groq'],
    };
    try {
      await ref.read(engineApiProvider)?.setLlm(order: order);
    } on ApiError {
      // shown unchanged; Settings can change it later
    }
    ref.invalidate(llmInfoProvider);
  }

  /// The first language model in use (what the check step tests).
  String get _firstLlm {
    final info = ref.read(llmInfoProvider).value;
    return info?.ready.firstOrNull ?? info?.order.firstOrNull ?? 'gemini';
  }

  Future<void> _check() async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    setState(() => _checking = true);
    final ids = {_firstLlm, if (!ref.read(prefsProvider).noGpu) _gpu};
    for (final id in ids) {
      try {
        ref.read(testResultsProvider.notifier).put(await api.testProvider(id));
      } on ApiError catch (e) {
        ref
            .read(testResultsProvider.notifier)
            .put(ProviderTest(id: id, ok: false, message: e.message, action: e.action));
      }
    }
    if (mounted) setState(() => _checking = false);
  }

  Future<void> _finish() async {
    await ref.read(prefsProvider.notifier).setSetupDone(true);
    if (mounted) context.go('/library');
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Container(
      color: MacosTheme.of(context).canvasColor,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(32, 48, 32, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (_step == 0) ...[
                      const KodamaMark(key: Key('brand-mark'), size: 52),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(Brand.name, key: const Key('brand-name'), style: t.largeTitle),
                            Text(Brand.tagline, key: const Key('brand-tagline'), style: t.title3),
                          ],
                        ),
                      ),
                    ] else
                      Expanded(
                        child: Text('Set up ${Brand.name}', style: t.largeTitle, overflow: TextOverflow.ellipsis),
                      ),
                    AppButton(
                      key: const Key('skip-setup'),
                      controlSize: ControlSize.regular,
                      secondary: true,
                      onPressed: _finish,
                      child: const Text('Skip for now'),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text('Any language → English for now', key: const Key('setup-languages'), style: t.caption1),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 18,
                  runSpacing: 4,
                  children: [
                    for (final (i, s) in titles.indexed)
                      Text(
                        '${i + 1}. $s',
                        key: Key('step-$i'),
                        style: t.body.copyWith(
                          fontWeight: i == _step ? FontWeight.w700 : FontWeight.w400,
                          color: i == _step ? null : Brand.grey,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                EngineBanner(allowInstall: !_blocked),
                Expanded(child: SingleChildScrollView(child: _body(t))),
                const SizedBox(height: 12),
                Row(
                  children: [
                    if (_step > 0)
                      AppButton(
                        key: const Key('back'),
                        controlSize: ControlSize.large,
                        secondary: true,
                        onPressed: () => setState(() => _step--),
                        child: const Text('Back'),
                      ),
                    const Spacer(),
                    if (_step < titles.length - 1)
                      AppButton(
                        key: const Key('next'),
                        controlSize: ControlSize.large,
                        onPressed: ref.watch(engineApiProvider) == null || _step == 0 && _blocked ? null : _next,
                        child: const Text('Continue'),
                      )
                    else
                      AppButton(
                        key: const Key('finish'),
                        controlSize: ControlSize.large,
                        onPressed: _checking ? null : _finish,
                        child: const Text('Start dubbing'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(MacosTypography t) => switch (_step) {
    0 => _scan(t),
    1 => _plan(t),
    2 => _keysStep(t),
    _ => _checkStep(t),
  };

  Widget _scan(MacosTypography t) {
    final hw = ref.watch(hardwareProvider);
    final status = ref.watch(engineStatusProvider).value;
    final running = status?.isRunning ?? false;
    final sys = running ? ref.watch(systemInfoProvider) : null;
    final s = sys?.value;
    final checks = hw.value == null ? <HardwareCheck>[] : assess(hw.value!);
    final rows = <(String, String, CheckLevel)>[
      for (final c in checks) (c.label, c.text, c.level),
      if (s != null) ...[
        (
          'Graphics',
          switch (s.localGpu) {
            LocalGpu(ok: true) && final l =>
              '${l.kind == 'cuda' ? '${l.name} (${l.memoryGb?.toStringAsFixed(0)} GB)' : '${s.chip} (${s.ramGb} GB)'}: '
                  'can make the voices on this $_computer${l.experimental ? ' (experimental, slow)' : ''}',
            LocalGpu(:final reason?) => reason,
            _ =>
              s.gpuKind == 'nvidia'
                  ? '${s.gpuName} (NVIDIA)'
                  : '${s.gpuName ?? 'No NVIDIA card'}: voices will be made on a cloud GPU (your own account)',
          },
          // a limitation, not a problem: the voices are made on a cloud GPU instead
          s.localGpu?.ok ?? false ? CheckLevel.ok : CheckLevel.info,
        ),
        (
          'Video tools',
          s.ffmpeg != null ? 'ffmpeg ${s.ffmpeg} found' : 'ffmpeg is missing (needed to read and write videos)',
          s.ffmpeg != null ? CheckLevel.ok : CheckLevel.warning,
        ),
      ],
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Let\'s set up ${Brand.name}. This is what it found on this $_computer; nothing is downloaded without asking.',
          style: t.body,
        ),
        const SizedBox(height: 12),
        if (hw.isLoading)
          Row(
            children: [const ProgressCircle(radius: 8), const SizedBox(width: 10), Text('Looking at this $_computer…')],
          ),
        for (final (k, v, level) in rows)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                MacosIcon(
                  key: Key('scan-icon-$k'),
                  switch (level) {
                    CheckLevel.ok => CupertinoIcons.checkmark_alt,
                    CheckLevel.info => CupertinoIcons.info_circle,
                    CheckLevel.warning => CupertinoIcons.exclamationmark_triangle_fill,
                    CheckLevel.blocker => Brand.errorIcon,
                  },
                  color: switch (level) {
                    CheckLevel.ok || CheckLevel.info => Brand.grey,
                    CheckLevel.warning => Brand.warning,
                    CheckLevel.blocker => Brand.error,
                  },
                  size: 16,
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 130,
                  child: Text(k, style: t.body.copyWith(fontWeight: FontWeight.w600)),
                ),
                Expanded(
                  child: Text(
                    v,
                    key: Key('scan-$k'),
                    style: level == CheckLevel.blocker ? t.body.copyWith(color: Brand.error) : t.body,
                  ),
                ),
              ],
            ),
          ),
        if (sys != null && sys.isLoading)
          const Row(children: [ProgressCircle(radius: 8), SizedBox(width: 10), Text('Checking the video tools…')]),
      ],
    );
  }

  String get _computer => Platform.isWindows ? 'PC' : 'Mac';

  /// A hardware blocker (too old a system, too little disk): Continue stays off.
  bool get _blocked {
    final f = ref.watch(hardwareProvider).value;
    return f != null && assess(f).any((c) => c.level == CheckLevel.blocker);
  }

  Widget _plan(MacosTypography t) {
    final sys = ref.watch(systemInfoProvider).value;
    final prefs = ref.watch(prefsProvider);
    final chosen = prefs.noGpu ? null : prefs.gpu;
    ProviderStatus? st(String id) => sys?.gpuProviders.where((p) => p.id == id).firstOrNull;
    final rec = recommend(sys);
    final local = sys?.localGpu;
    final all = [if (local != null && local.ok) localPlan(local), ...plans];
    String name(String id) => all.where((p) => p.id == id).firstOrNull?.title ?? providerName(id);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Where should the voices be made? The first one is used; the others are tried in order when it cannot '
          'run. You can change this later in Settings.',
          style: t.body,
        ),
        if (sys != null) ...[const SizedBox(height: 6), Text(rec.gpuWhy, key: const Key('gpu-why'), style: t.caption1)],
        const SizedBox(height: 12),
        for (final p in all) ...[
          _PlanCard(
            plan: p,
            selected: p.id == chosen,
            enabled: true,
            recommended: sys != null && p.id == rec.best,
            note: p.id == 'local' ? null : (st(p.id)?.quota ?? st(p.id)?.note),
            onTap: () => ref.read(prefsProvider.notifier).setGpu(p.id),
          ),
          if (p.id == 'local' && prefs.gpuOrder.contains('local'))
            const Padding(padding: EdgeInsets.fromLTRB(40, 0, 12, 10), child: LocalGpuPanel()),
        ],
        if (rec.localReason != null)
          Row(
            key: const Key('local-not-offered'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MacosIcon(CupertinoIcons.info_circle, size: 14, color: Brand.grey),
              const SizedBox(width: 6),
              Expanded(child: Text(rec.localReason!, style: t.caption1)),
            ],
          ),
        if (prefs.gpuOrder.length > 1) ...[
          const SizedBox(height: 8),
          Text(
            'Order: ${[for (final (i, id) in prefs.gpuOrder.indexed) '${i + 1}. ${name(id)}'].join(' · ')}',
            key: const Key('gpu-order-line'),
            style: t.caption1,
          ),
        ],
      ],
    );
  }

  Widget _keysStep(MacosTypography t) {
    final rec = recommend(ref.watch(systemInfoProvider).value);
    final gpu = ref.watch(prefsProvider).gpu;
    final order = ref.watch(prefsProvider).gpuOrder;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Keys are stored only in ${PlatformWords.yourComputer}\'s ${PlatformWords.keyStore}.', style: t.body),
        const SizedBox(height: 14),
        Text('Script writing (needed)', style: t.headline),
        const SizedBox(height: 6),
        Text(
          'A language model writes the English script. What would you like to use? You can change it later.',
          style: t.caption1,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final (id, label) in const [
              ('free', 'Free cloud models'),
              ('keys', 'My own API keys'),
              ('local', 'Models on this computer'),
            ])
              _Choice(
                key: Key('llm-plan-$id'),
                label: id == rec.llmPlan ? '$label (suggested)' : label,
                selected: _llmPlan == id,
                enabled: id != 'local' || rec.localLlmOk || _llmPlan == 'local',
                onTap: () => _chooseLlm(id),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          switch (_llmPlan) {
            'keys' => 'OpenAI, Anthropic or OpenRouter, paid per use through your own account.',
            'local' =>
              'Ollama or LM Studio on this computer: private and free, but small models translate worse. '
                  'Needs a model running before you dub.',
            _ => '${rec.llmWhy} A Groq key is the backup when Gemini isn\'t answering or its free limit is used up.',
          },
          key: const Key('llm-plan-note'),
          style: t.caption1,
        ),
        if (!rec.localLlmOk && rec.localLlmReason != null)
          Text('Models on this computer: ${rec.localLlmReason}', key: const Key('llm-local-reason'), style: t.caption1),
        const SizedBox(height: 10),
        LlmSection(keys: _keys, compact: true, only: _llmPlan == 'free' ? const ['gemini', 'groq'] : null),
        if (gpu == 'colab' || gpu == 'kaggle' || order.contains('kaggle')) ...[
          const SizedBox(height: 10),
          Text('GPU account', style: t.headline),
          const SizedBox(height: 8),
          if (gpu == 'colab') const ColabSignInPanel(),
          if (gpu == 'kaggle' || order.take(2).contains('kaggle')) ...[
            const SizedBox(height: 8),
            Text('Kaggle token: kaggle.com → Settings → API → Generate New Token.', style: t.caption1),
            const SizedBox(height: 6),
            KeyRow(name: 'kaggle', controller: _keys['kaggle']!, optional: gpu != 'kaggle'),
          ],
        ],
      ],
    );
  }

  Widget _checkStep(MacosTypography t) {
    final results = ref.watch(testResultsProvider);
    final llm = ref.watch(llmInfoProvider).value;
    final first = llm?.ready.firstOrNull ?? llm?.order.firstOrNull ?? 'gemini';
    final ids = [first, if (!ref.watch(prefsProvider).noGpu) ref.watch(prefsProvider).gpu];
    final names = {for (final p in llm?.providers ?? const <LlmProvider>[]) p.id: '${p.label} (script)'};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(_checking ? 'Checking…' : 'Final check', style: t.headline),
        const SizedBox(height: 10),
        for (final id in ids)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 150,
                  child: Text(names[id] ?? providerName(id), style: t.body.copyWith(fontWeight: FontWeight.w600)),
                ),
                Expanded(
                  child: results[id] == null
                      ? (_checking
                            ? const Align(alignment: Alignment.centerLeft, child: ProgressCircle(radius: 7))
                            : const SizedBox())
                      : TestResultLine(id),
                ),
              ],
            ),
          ),
        const SizedBox(height: 8),
        if (!_checking && ids.any((id) => results[id]?.ok == false))
          Text(
            'You can fix this now (Back) or later in Settings. Jobs show the same advice when they need it.',
            style: t.caption1,
          ),
        AppButton(
          key: const Key('check-again'),
          controlSize: ControlSize.regular,
          secondary: true,
          onPressed: _checking ? null : _check,
          child: const Text('Check again'),
        ),
      ],
    );
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({
    required this.plan,
    required this.selected,
    required this.enabled,
    required this.recommended,
    required this.onTap,
    this.note,
  });

  final Plan plan;
  final bool selected, enabled, recommended;
  final String? note;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final accent = Brand.strong(context);
    return GestureDetector(
      key: Key('plan-${plan.id}'),
      onTap: enabled ? onTap : null,
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: selected ? accent : CupertinoColors.systemGrey4, width: selected ? 2 : 1),
            color: selected ? accent.withValues(alpha: 0.06) : null,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MacosIcon(
                selected ? CupertinoIcons.largecircle_fill_circle : CupertinoIcons.circle,
                color: selected ? accent : Brand.grey,
                size: 18,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(plan.title, style: t.headline),
                        if (recommended) ...[
                          const SizedBox(width: 8),
                          Badge(
                            'Suggested for this ${Platform.isWindows ? 'PC' : 'Mac'}',
                            Brand.grey,
                            key: Key('suggested-${plan.id}'),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(plan.summary, style: t.body),
                    const SizedBox(height: 4),
                    Text('Needs: ${plan.needs.join(' · ')}', style: t.caption1),
                    if (note != null) Text(note!, style: t.caption1.copyWith(color: Brand.grey)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One choice of a small segmented group (a rounded box; the chosen one outlined).
class _Choice extends StatelessWidget {
  const _Choice({super.key, required this.label, required this.selected, required this.onTap, this.enabled = true});

  final String label;
  final bool selected, enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = Brand.strong(context);
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: selected ? accent : CupertinoColors.systemGrey4, width: selected ? 2 : 1),
            color: selected ? accent.withValues(alpha: 0.06) : null,
          ),
          child: Text(label, style: MacosTheme.of(context).typography.body),
        ),
      ),
    );
  }
}

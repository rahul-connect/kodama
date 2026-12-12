import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/platform/words.dart';
import 'package:kodama/core/ui/app_button.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/brand.dart';
import '../../../core/ui/tick_box.dart';
import '../../setup/application/setup_gaps.dart';
import '../../setup/presentation/setup_wizard.dart' show systemInfoProvider;
import 'local_gpu_panel.dart';
import 'provider_widgets.dart';

/// `GET /v1/gpu/settings` (the Colab plan); read again after a change.
final gpuSettingsProvider = FutureProvider<GpuSettings?>((ref) async {
  final api = ref.watch(engineApiProvider);
  try {
    return await api?.gpuSettings();
  } on ApiError {
    return null;
  }
});

/// Where voices are made, in the user's order (Settings → AI services and the wizard's "How to dub"): a tick per way
/// (ticked = used), the first ticked one is tried first, the up arrow moves one earlier. "This computer" is always
/// listed: greyed out with the reason when it cannot make voices. Colab and Kaggle show what Kodama used of their
/// quota only once the account is connected; Colab also has the plan (Free / Pro / Pro+).
class GpuOrderList extends ConsumerWidget {
  const GpuOrderList({super.key, required this.prefs, this.testButtons = true});

  final AppPrefs prefs;

  /// Settings has a Test button per row; the wizard tests in its last step instead.
  final bool testButtons;

  static const names = {
    'local': 'This computer',
    'colab': 'Google Colab',
    'kaggle': 'Kaggle',
    'manual': 'Colab in your browser (manual)',
  };

  static String desc(String p, LocalGpu? l) => switch (p) {
    'local' when l?.ok ?? false =>
      'Voices are made on ${l!.kind == 'cuda' ? 'your ${l.name ?? 'NVIDIA card'}' : PlatformWords.thisComputer} itself'
          '${l.experimental ? ' (experimental, slower than Colab)' : ''}. The voice models (~${l.downloadGb.toStringAsFixed(0)} '
          'GB) are downloaded automatically after you approve.',
    'local' => l?.reason ?? 'Checking whether ${PlatformWords.thisComputer} can make the voices…',
    'colab' => 'Your Google account; runs by itself.',
    'kaggle' => 'Your Kaggle account; runs by itself (about 30 free GPU hours a week).',
    _ =>
      'You open Kodama\'s notebook in Colab yourself and bring the results back. Use it if automatic Colab doesn\'t '
          'work.',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    final order = prefs.gpuOrder;
    final sys = ref.watch(systemInfoProvider).value;
    final local = sys?.localGpu;
    final localOk = local?.ok ?? false;
    final shown = [...order, ...allGpuProviders.where((p) => !order.contains(p))];
    final n = ref.read(prefsProvider.notifier);
    final tests = ref.watch(testResultsProvider);
    final colab = ref.watch(colabSignInProvider).value;
    final scan = {for (final s in sys?.gpuProviders ?? const <ProviderStatus>[]) s.id: s};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (order.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: WarningLine(
              'None is ticked: videos cannot be dubbed until you tick one. "Only English subtitles" still works.',
              key: Key('gpu-none'),
            ),
          ),
        for (final p in shown)
          _row(context, t, p, order, n, tests[p], scan[p], colab, local,
              enabled: p != 'local' || localOk || order.contains('local')),
      ],
    );
  }

  Widget _row(
    BuildContext context,
    MacosTypography t,
    String p,
    List<String> order,
    Prefs n,
    ProviderTest? test,
    ProviderStatus? scan,
    SignInState? colab,
    LocalGpu? local, {
    required bool enabled,
  }) {
    final on = order.contains(p);
    final pos = order.indexOf(p);
    return Opacity(
      key: Key('gpu-row-$p'),
      opacity: enabled ? 1 : 0.5,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          border: Border.all(color: MacosTheme.of(context).dividerColor),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: TickBox(
                key: Key('gpu-on-$p'),
                semanticLabel: 'Use ${names[p]}',
                value: on,
                // every one can be switched off (then dubbing explains what to set up)
                onChanged: enabled ? (v) => n.setGpuOrder(v ? [...order, p] : order.where((x) => x != p).toList()) : null,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(names[p]!, style: t.headline),
                      if (on)
                        Badge(ordinal(pos + 1), Brand.grey, key: Key('gpu-role-$p'))
                      else if (enabled)
                        Badge('Not used', Brand.grey),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    desc(p, local),
                    key: p == 'local' && !enabled ? const Key('gpu-local-reason') : Key('gpu-desc-$p'),
                    style: t.caption1,
                  ),
                  if (p == 'local' && enabled && on) const LocalGpuPanel(),
                  if (p == 'colab') const ColabPlanPicker(),
                  if (p != 'local') _status(t, p, test, scan, colab),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (pos > 0)
              IconBtn(
                tooltip: 'Try this one earlier',
                controlSize: ControlSize.small,
                key: Key('gpu-up-$p'),
                icon: CupertinoIcons.arrow_up,
                onPressed: () => n.setGpuOrder(
                  [...order]
                    ..remove(p)
                    ..insert(pos - 1, p),
                ),
              ),
            if (testButtons && enabled) TestButton(p),
          ],
        ),
      ),
    );
  }

  /// The last test, else: a connected account's usage ("Kodama used ~1.4 units this month"); a missing tool's
  /// reason; nothing before the account is connected.
  static Widget _status(MacosTypography t, String p, ProviderTest? test, ProviderStatus? scan, SignInState? colab) {
    final key = Key('gpu-status-$p');
    Widget line(bool ok, String text) =>
        Padding(key: key, padding: const EdgeInsets.only(top: 3), child: ok ? OkLine(text) : WarningLine(text));
    if (test != null && !test.ok) {
      return line(false, '${test.message}${(test.action ?? '').isEmpty ? '' : '  ${test.action}'}');
    }
    if (gpuConnected(p, scan: scan, colab: colab)) {
      return line(true, scan?.usage?.text ?? 'Connected');
    }
    if (test != null) return line(true, test.message);
    // a missing tool (not a missing sign-in: Kaggle's token is asked for next to it)
    if (scan != null && scan.status != 'ready' && p == 'colab') return line(false, scan.message ?? 'Not set up');
    return const SizedBox.shrink();
  }
}

/// The user's Colab plan (Free / Pro: 100 / Pro+: 500 units a month): sets the monthly total Kodama shows and plans
/// with; Free shows none.
class ColabPlanPicker extends ConsumerWidget {
  const ColabPlanPicker({super.key});

  static const plans = [('free', 'Free'), ('pro', 'Pro: 100 units'), ('pro_plus', 'Pro+: 500 units')];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    final g = ref.watch(gpuSettingsProvider).value;
    final api = ref.watch(engineApiProvider);
    if (api == null) return const SizedBox.shrink();
    Future<void> pick(String id) async {
      try {
        await api.setGpuSettings(colabPlan: id);
      } on ApiError {
        return; // unchanged; shown as before
      }
      ref.invalidate(gpuSettingsProvider);
      ref.invalidate(systemInfoProvider); // the usage line's monthly total
    }

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        key: const Key('colab-plan'),
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('Your Colab plan:', style: t.caption1),
          for (final (id, label) in plans)
            _Seg(
              key: Key('colab-plan-$id'),
              label: label,
              selected: g?.colabPlan == id,
              onTap: () => pick(id),
            ),
          Text('a month', style: t.caption1),
        ],
      ),
    );
  }
}

class _Seg extends StatelessWidget {
  const _Seg({super.key, required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = Brand.strong(context);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: selected ? accent : Brand.border, width: selected ? 1.5 : 1),
          color: selected ? accent.withValues(alpha: 0.06) : null,
        ),
        child: Text(label, style: MacosTheme.of(context).typography.caption1),
      ),
    );
  }
}

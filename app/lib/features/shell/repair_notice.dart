import 'package:flutter/cupertino.dart';
import 'package:kodama/core/ui/app_alert.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/api/models.dart';
import '../../core/engine/engine_providers.dart';
import '../../core/ui/app_button.dart';
import '../../core/ui/brand.dart';
import '../setup/presentation/runtime_install.dart' show runtimePathsProvider;

/// M7d `GET /v1/health`, asked every time an engine comes up (and after a repair).
final healthProvider = FutureProvider.autoDispose<HealthInfo?>((ref) async {
  final api = ref.watch(engineApiProvider);
  if (api == null) return null;
  try {
    return await api.health();
  } on ApiError {
    return null; // an older engine or a hiccup: nothing to show
  }
});

/// The engine's self-check found something missing or broken: what, and Repair (asks first, then downloads and
/// goes on). Minor problems (a model that downloads by itself when used) are not shown.
class RepairNotice extends ConsumerStatefulWidget {
  const RepairNotice({super.key});

  @override
  ConsumerState<RepairNotice> createState() => _RepairNoticeState();
}

class _RepairNoticeState extends ConsumerState<RepairNotice> {
  bool _busy = false;
  String? _failed;

  Future<void> _repair(List<HealthProblem> problems) async {
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.wrench, size: 48),
        title: const Text('Repair Kodama?'),
        message: Text(
          'Kodama downloads again what is missing (${problems.map((p) => p.id).join(', ')}) into its own '
          'folder. Your videos, jobs and keys are not touched.',
        ),
        primaryButton: PushButton(
          key: const Key('confirm-repair'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Repair'),
        ),
        secondaryButton: PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Not now'),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _failed = null;
    });
    try {
      final engineItems = [
        for (final p in problems)
          if (p.repair == 'engine') p.id,
      ];
      if (engineItems.isNotEmpty) await ref.read(engineApiProvider)?.repair(engineItems);
      if (problems.any((p) => p.repair == 'runtime') && ref.read(runtimePathsProvider) != null) {
        await ref.read(engineSupervisorProvider).reinstall(); // the engine starts again by itself afterwards
      }
    } on ApiError catch (e) {
      _failed = '${e.message} ${e.action}';
    } finally {
      if (mounted) setState(() => _busy = false);
      ref.invalidate(healthProvider);
    }
  }

  @override
  Widget build(BuildContext context) {
    final h = ref.watch(healthProvider).value;
    final problems = h?.blocking ?? const <HealthProblem>[];
    if (problems.isEmpty && _failed == null) return const SizedBox.shrink();
    final t = MacosTheme.of(context).typography;
    final canRepair =
        problems.any((p) => p.repair == 'engine') ||
        (problems.any((p) => p.repair == 'runtime') && ref.watch(runtimePathsProvider) != null);
    return Container(
      key: const Key('repair-notice'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Brand.warning.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Something Kodama needs is missing', style: t.headline),
          const SizedBox(height: 4),
          for (final p in problems) WarningLine(p.message, style: t.body),
          if (!canRepair && problems.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(problems.first.action, style: t.body),
            ),
          if (_failed != null) ErrorLine(_failed!),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              if (canRepair)
                AppButton(
                  key: const Key('repair'),
                  controlSize: ControlSize.regular,
                  onPressed: _busy ? null : () => _repair(problems),
                  child: Text(_busy ? 'Repairing…' : 'Repair'),
                ),
              AppButton(
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: _busy ? null : () => ref.invalidate(healthProvider),
                child: const Text('Check again'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

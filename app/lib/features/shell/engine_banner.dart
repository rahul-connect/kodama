import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:aidub_studio/core/ui/app_button.dart';

import '../../core/engine/engine_providers.dart';
import '../../core/ui/brand.dart';
import '../../core/engine/engine_supervisor.dart';
import '../setup/presentation/runtime_install.dart';

/// Shown above the library while the engine is not running: what happened and what to do.
/// A release build without its runtime shows the install panel here instead (M7b).
class EngineBanner extends ConsumerWidget {
  const EngineBanner({super.key, this.allowInstall = true});

  /// False while the setup wizard found a blocker (e.g. too old a system): nothing to install then.
  final bool allowInstall;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(engineStatusProvider).value;
    if (s == null || s.isRunning) return const SizedBox.shrink();
    if (RuntimeInstallPanel.shows(s)) {
      return allowInstall ? RuntimeInstallPanel(status: s) : const SizedBox.shrink();
    }
    final t = MacosTheme.of(context).typography;
    final failed = s.phase == EnginePhase.failed;
    // A failed install of a release build: Try again + Show log (not "Restart engine").
    final rt = ref.watch(runtimePathsProvider);
    final installFailed = failed && rt != null && !rt.ready;
    return Container(
      key: const Key('engine-banner'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: (failed ? CupertinoColors.systemRed : CupertinoColors.systemOrange).withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (!failed) const Padding(padding: EdgeInsets.only(right: 10, top: 2), child: ProgressCircle(radius: 7)),
        if (failed)
          const Padding(
            padding: EdgeInsets.only(right: 10, top: 2),
            child: MacosIcon(Brand.errorIcon, color: Brand.error, size: 16),
          ),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(s.message, style: t.headline),
            if (s.action != null) Text('What to do: ${s.action}', style: t.body),
            if (failed && (s.detail ?? '').trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(s.detail!.trim(), style: t.caption2.copyWith(fontFamily: 'Menlo'), maxLines: 8),
            ],
          ]),
        ),
        if (installFailed)
          Wrap(spacing: 8, children: [
            AppButton(
              key: const Key('install-log'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () => showInstallLog(context, rt),
              child: const Text('Show log'),
            ),
            AppButton(
              key: const Key('install-again'),
              controlSize: ControlSize.regular,
              onPressed: () => ref.read(engineSupervisorProvider).install(),
              child: const Text('Try again'),
            ),
          ])
        else if (failed)
          AppButton(
            controlSize: ControlSize.regular,
            onPressed: () => ref.read(engineSupervisorProvider).restart(),
            child: const Text('Restart engine'),
          ),
      ]),
    );
  }
}

/// A dot + one line for the sidebar.
class EngineStatusLine extends ConsumerWidget {
  const EngineStatusLine({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(engineStatusProvider).value;
    final color = switch (s?.phase) {
      EnginePhase.running => CupertinoColors.systemGrey,
      EnginePhase.failed => CupertinoColors.systemRed,
      _ => CupertinoColors.systemOrange,
    };
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Row(children: [
        Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(s?.isRunning == true ? 'Engine running' : (s?.message ?? 'Starting…'),
              style: MacosTheme.of(context).typography.caption1, overflow: TextOverflow.ellipsis),
        ),
      ]),
    );
  }
}

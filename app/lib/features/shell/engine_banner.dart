import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';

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
        color: (failed ? Brand.error : Brand.warning).withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (!failed) const Padding(padding: EdgeInsets.only(right: 10, top: 2), child: ProgressCircle(radius: 7)),
        if (failed)
          Padding(
            padding: EdgeInsets.only(right: 10, top: 2),
            child: MacosIcon(Brand.errorIcon, color: Brand.error, size: 16),
          ),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(s.message, style: t.headline),
            if (s.action != null) Text('What to do: ${s.action}', style: t.body),
            if (failed && (s.detail ?? '').trim().isNotEmpty) _Details(s.detail!.trim()),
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

/// The technical reason behind a failure, only after a click on Details (plain words stay above it).
class _Details extends StatefulWidget {
  const _Details(this.text);

  final String text;

  @override
  State<_Details> createState() => _DetailsState();
}

class _DetailsState extends State<_Details> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        TextBtn(
          key: const Key('engine-details'),
          label: _open ? 'Hide details' : 'Details',
          onPressed: () => setState(() => _open = !_open),
        ),
        if (_open) ...[
          const SizedBox(height: 4),
          SelectableText(widget.text, key: const Key('engine-details-text'),
              style: t.caption2.copyWith(fontFamily: 'Menlo'), maxLines: 8),
        ],
      ]),
    );
  }
}

/// The engine's state as a coloured dot + a few words, in the sidebar and Settings → Engine: green "Engine running"
/// (green is used for nothing else), orange "Engine starting…", red "Engine stopped · Restart" (Restart restarts it
/// at once). Hover explains what the engine is.
class EngineStatusDot extends ConsumerWidget {
  const EngineStatusDot({super.key, this.style});

  final TextStyle? style;

  static const hover = 'Kodama\'s background engine prepares videos and talks to your GPU.';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(engineStatusProvider).value;
    final phase = s?.phase ?? EnginePhase.starting;
    final running = s?.isRunning == true;
    final starting = !running &&
        (phase.isStarting || phase == EnginePhase.installing || phase == EnginePhase.stopping || phase == EnginePhase.running);
    final (color, label) = running
        ? (Brand.engineGreen, 'Engine running')
        : starting
        ? (Brand.warning, 'Engine starting…')
        : (Brand.error, 'Engine stopped');
    final canRestart = !running && !starting && (phase == EnginePhase.failed || phase == EnginePhase.stopped);
    final ts = style ?? MacosTheme.of(context).typography.caption1;
    return MacosTooltip(
      message: hover,
      child: Row(key: const Key('engine-dot'), mainAxisSize: MainAxisSize.min, children: [
        Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 8),
        Flexible(child: Text(label, key: const Key('engine-status'), style: ts, overflow: TextOverflow.ellipsis)),
        if (canRestart) ...[
          Text(' · ', style: ts),
          GestureDetector(
            key: const Key('engine-restart'),
            behavior: HitTestBehavior.opaque,
            onTap: () => ref.read(engineSupervisorProvider).restart(),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Text('Restart',
                  style: ts.copyWith(fontWeight: FontWeight.w600, decoration: TextDecoration.underline)),
            ),
          ),
        ],
      ]),
    );
  }
}

/// The sidebar's bottom line.
class EngineStatusLine extends StatelessWidget {
  const EngineStatusLine({super.key});

  @override
  Widget build(BuildContext context) =>
      const Padding(padding: EdgeInsets.all(12), child: Align(alignment: Alignment.centerLeft, child: EngineStatusDot()));
}

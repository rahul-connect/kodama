import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:aidub_studio/core/ui/app_button.dart';

import '../../../core/engine/engine_providers.dart';
import '../../../core/engine/engine_supervisor.dart';
import '../../../core/engine/runtime.dart';
import '../../../core/platform/hardware.dart';
import '../../../core/ui/brand.dart';

/// This computer, read once (tests override it).
final hardwareProvider = FutureProvider<HardwareFacts>((ref) => readHardware());

/// Where the runtime goes (null in a dev build). Tests override it.
final runtimePathsProvider = Provider<RuntimePaths?>((ref) => RuntimePaths.bundled());

/// The first-run install of a release build (M7b), shown in the setup wizard and in the engine banner:
/// asks first, then shows each step with a progress bar; on failure what happened, Try again and Show log.
class RuntimeInstallPanel extends ConsumerWidget {
  const RuntimeInstallPanel({super.key, required this.status});

  final EngineStatus status;

  static bool shows(EngineStatus? s) =>
      s != null &&
      (s.phase == EnginePhase.needsInstall || s.phase == EnginePhase.installing || s.phase == EnginePhase.needsRepair);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    final where = ref.watch(runtimePathsProvider)?.root ?? 'Kodama\'s own folder';
    final p = status.progress;
    return Container(
      key: const Key('runtime-install'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Brand.card(context),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: CupertinoColors.systemGrey4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (status.phase == EnginePhase.needsRepair) ...[
            Text(status.message, key: const Key('runtime-repair-title'), style: t.headline),
            const SizedBox(height: 4),
            for (final line in (status.detail ?? '').split('\n').where((l) => l.trim().isNotEmpty))
              WarningLine(line, style: t.body),
            const SizedBox(height: 4),
            Text(status.action ?? '', style: t.body),
            const SizedBox(height: 8),
            AppButton(
              key: const Key('runtime-repair-go'),
              controlSize: ControlSize.large,
              onPressed: () => ref.read(engineSupervisorProvider).install(),
              child: const Text('Repair'),
            ),
          ] else if (status.phase == EnginePhase.needsInstall) ...[
            Text('Install Kodama\'s tools', style: t.headline),
            const SizedBox(height: 4),
            Text(
              'To dub videos, Kodama installs its own copy of Python, the speech and audio tools and ffmpeg '
              '(under 1 GB, usually 5–10 minutes; the speech model, about 1.5 GB, follows the first time a video has no '
              'subtitles). They go into its own folder; nothing else on your '
              '${Platform.isWindows ? 'PC' : 'Mac'} is changed.',
              style: t.body,
            ),
            const SizedBox(height: 2),
            Text(where, key: const Key('runtime-where'), style: t.caption1),
            const SizedBox(height: 8),
            AppButton(
              key: const Key('runtime-install-go'),
              controlSize: ControlSize.large,
              onPressed: () => ref.read(engineSupervisorProvider).install(),
              child: const Text('Install'),
            ),
          ] else ...[
            Text(status.message, key: const Key('runtime-step'), style: t.headline),
            const SizedBox(height: 6),
            SizedBox(width: 420, child: ProgressBar(key: const Key('runtime-bar'), value: ((p?.overall ?? 0) * 100).toDouble())),
            const SizedBox(height: 4),
            Text(
              p == null ? '' : 'Step ${p.step} of ${InstallProgress.steps}${p.detail.isEmpty ? '' : ' · ${p.detail}'}',
              key: const Key('runtime-detail'),
              style: t.caption1,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text('You can leave this window open; Kodama starts by itself when it is done.', style: t.caption1),
          ],
        ],
      ),
    );
  }
}

/// The install log in a sheet (Show log after a failed install).
Future<void> showInstallLog(BuildContext context, RuntimePaths? paths) {
  final f = paths?.logFile;
  final text = f != null && f.existsSync() ? f.readAsStringSync() : 'No log yet.';
  return showMacosSheet<void>(
    context: context,
    builder: (ctx) => MacosSheet(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Install log', style: MacosTheme.of(ctx).typography.title2),
            const SizedBox(height: 8),
            Expanded(
              child: SingleChildScrollView(
                child: SelectableText(
                  text,
                  key: const Key('install-log-text'),
                  style: MacosTheme.of(ctx).typography.caption1.copyWith(fontFamily: 'Menlo'),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                key: const Key('install-log-close'),
                controlSize: ControlSize.large,
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Close'),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

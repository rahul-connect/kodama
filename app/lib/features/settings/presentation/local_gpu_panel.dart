import 'dart:async';
import 'package:kodama/core/ui/app_alert.dart';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/words.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../../setup/presentation/setup_wizard.dart' show systemInfoProvider;

/// M7d `GET /v1/gpu/local`: this computer as a GPU (hardware check, voice tools).
final localGpuProvider = FutureProvider.autoDispose<LocalGpu?>((ref) async {
  final api = ref.watch(engineApiProvider);
  if (api == null) return null;
  try {
    return await api.localGpu();
  } on ApiError {
    return null;
  }
});

/// "This computer" under its row in the GPU list (Settings, and the wizard when it is chosen): what the download
/// is, a Download button that explains the size first and asks, progress while it downloads, Remove when done.
/// Not offered (the hardware check failed): one plain line why.
class LocalGpuPanel extends ConsumerStatefulWidget {
  const LocalGpuPanel({super.key});

  @override
  ConsumerState<LocalGpuPanel> createState() => _LocalGpuPanelState();
}

class _LocalGpuPanelState extends ConsumerState<LocalGpuPanel> {
  Timer? _poll;
  String? _error;

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _follow(LocalGpu? l) {
    if (l != null && l.installing) {
      _poll ??= Timer.periodic(const Duration(seconds: 2), (_) => ref.invalidate(localGpuProvider));
    } else if (_poll != null) {
      _poll!.cancel();
      _poll = null;
      // the provider row is ready now (or says what failed); not during this build
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.invalidate(systemInfoProvider);
      });
    }
  }

  Future<void> _download(LocalGpu l) async {
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.arrow_down_circle, size: 48),
        title: const Text('Download the voice tools?', key: Key('local-explain')),
        message: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('To make the voices on ${PlatformWords.thisComputer}, Kodama downloads about '
              '${l.downloadGb.toStringAsFixed(0)} GB into its own folder:'),
          const SizedBox(height: 6),
          for (final (label, gb) in l.items) Text('• $label · ${gb.toStringAsFixed(1)} GB', textAlign: TextAlign.center),
          const SizedBox(height: 6),
          Text('Nothing else on ${PlatformWords.thisComputer} changes. Settings can remove it again.'
              '${l.experimental ? ' Experimental: voices are made slowly here.' : ''}'),
        ]),
        primaryButton: PushButton(
          key: const Key('local-explain-ok'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Download'),
        ),
        secondaryButton: PushButton(
          key: const Key('local-explain-later'),
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Not now'),
        ),
      ),
    );
    if (ok != true) return;
    try {
      await ref.read(engineApiProvider)?.installLocalGpu();
      setState(() => _error = null);
    } on ApiError catch (e) {
      setState(() => _error = e.message);
    }
    ref.invalidate(localGpuProvider);
  }

  Future<void> _remove(LocalGpu l) async {
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
        title: const Text('Remove the voice tools?'),
        message: Text('This frees about ${l.downloadGb.toStringAsFixed(0)} GB. To make voices on '
            '${PlatformWords.thisComputer} again, they are downloaded again.'),
        primaryButton: PushButton(
          key: const Key('local-remove-ok'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Remove'),
        ),
        secondaryButton: PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
      ),
    );
    if (ok != true) return;
    try {
      await ref.read(engineApiProvider)?.removeLocalGpu();
    } on ApiError catch (e) {
      setState(() => _error = e.message);
    }
    ref.invalidate(localGpuProvider);
    ref.invalidate(systemInfoProvider);
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final l = ref.watch(localGpuProvider).value;
    _follow(l);
    if (l == null) return const SizedBox.shrink();
    if (!l.ok) return Text(l.reason ?? '', key: const Key('local-reason'), style: t.caption1);
    final gb = l.downloadGb.toStringAsFixed(0);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (l.speed != null) Text(l.speed!, key: const Key('local-speed'), style: t.caption1),
        const SizedBox(height: 4),
        switch (l.state) {
          'ready' => Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              const OkLine('Voice tools downloaded', key: Key('local-ready')),
              AppButton(
                key: const Key('local-remove'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: () => _remove(l),
                child: const Text('Remove'),
              ),
            ]),
          'installing' => Column(key: const Key('local-progress'), crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                width: 320,
                child: ProgressBar(value: l.steps == 0 ? 0 : 100 * l.stepsDone / l.steps),
              ),
              const SizedBox(height: 3),
              Text('Downloading ${l.step ?? 'the voice tools'} (step ${l.stepsDone + 1} of ${l.steps}). '
                  'You can keep using Kodama; Colab or Kaggle is used meanwhile.', style: t.caption1),
            ]),
          _ => Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              if (l.state == 'failed' && l.error != null)
                WarningLine(l.error!, key: const Key('local-failed'))
              else
                Text('Needs the voice tools: a download of about $gb GB.', style: t.caption1),
              AppButton(
                key: const Key('local-download'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: () => _download(l),
                child: Text(l.state == 'failed' ? 'Download again' : 'Download ($gb GB)'),
              ),
            ]),
        },
        if (_error != null) Padding(padding: const EdgeInsets.only(top: 4), child: WarningLine(_error!)),
      ]),
    );
  }
}

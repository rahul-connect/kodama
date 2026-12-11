import 'dart:async';
import 'package:kodama/core/ui/app_alert.dart';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';

import '../../../core/api/engine_api.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/brand.dart';
import '../../../core/ui/tick_box.dart';

/// Settings → GPU → "Speed up GPU setup" (M7c): one switch per provider (off by default), the space the stored copy
/// uses, and Delete. Kaggle only for now; Colab shows "Not available yet" with the engine's one-line reason.
class GpuCacheSection extends ConsumerStatefulWidget {
  const GpuCacheSection({super.key, required this.initial, this.pollEvery = const Duration(seconds: 2)});

  final GpuSettings initial;
  final Duration pollEvery;

  @override
  ConsumerState<GpuCacheSection> createState() => _GpuCacheSectionState();
}

class _GpuCacheSectionState extends ConsumerState<GpuCacheSection> {
  late GpuSettings _g = widget.initial;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _pollIfBusy();
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  EngineApi? get _api => ref.read(engineApiProvider);

  void _show(GpuSettings? g) {
    if (!mounted || g == null) return;
    setState(() => _g = g);
    _pollIfBusy();
  }

  /// While a delete runs, read the settings again until it is done.
  void _pollIfBusy() {
    _poll?.cancel();
    if (!_g.envCache.values.any((c) => c.status == 'deleting')) return;
    _poll = Timer(widget.pollEvery, () async {
      try {
        _show(await _api?.gpuSettings());
      } on ApiError {
        _pollIfBusy();
      }
    });
  }

  Future<void> _set(String p, bool on) async {
    try {
      _show(await _api?.setEnvCache(p, on));
    } on ApiError {
      // shown as unchanged
    }
  }

  Future<void> _delete(String p, EnvCache c) async {
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
        title: const Text('Delete the stored GPU setup?'),
        message: Text('This deletes the private Kaggle notebook that holds it (${bytesText(c.bytes ?? 0)}) and turns '
            'this off. The next Kaggle run installs everything again.'),
        primaryButton: PushButton(
          key: const Key('confirm-delete-gpu-cache'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Delete'),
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
      _show(await _api?.deleteEnvCache(p));
    } on ApiError {
      // shown as unchanged
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Speed up GPU setup', style: t.headline),
        const SizedBox(height: 3),
        Text(
          'Every GPU run normally installs the voice tools first. Kodama can keep a ready copy in your own account '
          'instead, so later runs only unpack it. The first run after turning this on takes as long as before and '
          'stores the copy at the end.',
          style: t.caption1,
        ),
        const SizedBox(height: 8),
        _row(t, 'kaggle', 'Kaggle: keep a ready copy with my Kaggle notebooks'),
        const SizedBox(height: 10),
        _row(t, 'colab', 'Colab: keep a ready copy on my Google Drive'),
      ],
    );
  }

  Widget _row(MacosTypography t, String p, String label) {
    final c = _g.envCache[p] ?? const EnvCache();
    final deleting = c.status == 'deleting';
    final String note;
    if (!c.available) {
      note = c.message ?? 'Not available yet.';
    } else if (c.bytes != null) {
      note = 'Uses ${bytesText(c.bytes!)} in one of your private Kaggle notebooks.';
    } else if (c.on) {
      note = 'On. The next Kaggle run stores the copy.';
    } else {
      note = 'Stored as the output of a private Kaggle notebook. Nothing to set up.';
    }
    return Column(
      key: Key('gpu-cache-$p'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TickBox(
          key: Key('gpu-cache-$p-toggle'),
          value: c.on,
          onChanged: !c.available || deleting ? null : (v) => _set(p, v),
          label: Text(label, style: t.body.copyWith(color: c.available ? null : Brand.grey)),
        ),
        const SizedBox(height: 3),
        Text(note, key: Key('gpu-cache-$p-note'), style: t.caption1),
        if (deleting)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Deleting the stored copy', key: Key('gpu-cache-$p-deleting'), style: t.caption1),
          ),
        if (c.available && c.message != null && !deleting)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: WarningLine(c.message!, key: Key('gpu-cache-$p-problem')),
          ),
        if (c.available && c.bytes != null && !deleting) ...[
          const SizedBox(height: 6),
          AppButton(
            key: Key('gpu-cache-$p-delete'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: () => _delete(p, c),
            child: const Text('Delete stored copy'),
          ),
        ],
      ],
    );
  }
}

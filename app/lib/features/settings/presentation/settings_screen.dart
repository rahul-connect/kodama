import 'dart:io';
import 'package:kodama/core/ui/app_alert.dart';
import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:kodama/core/platform/words.dart';

import '../../../core/ui/brand.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_launch.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/engine/engine_supervisor.dart';
import '../../../core/platform/desktop.dart';
import '../../../core/engine/runtime.dart' show appSupportDir;
import '../../../core/prefs/app_prefs.dart';
import '../../setup/presentation/runtime_install.dart' show runtimePathsProvider;
import '../../../core/ui/tick_box.dart';
import '../../setup/presentation/setup_wizard.dart' show systemInfoProvider;
import '../application/key_handover.dart';
import '../data/keys_store.dart';
import 'gpu_cache_section.dart';
import 'local_gpu_panel.dart';
import 'keychain_notice.dart';
import 'llm_section.dart';
import 'uninstall_sheet.dart';
import '../../shell/engine_banner.dart' show EngineStatusDot;
import 'appearance_picker.dart';
import 'provider_widgets.dart';

/// `GET /v1/storage`; refreshed after a cleanup.
final storageProvider = FutureProvider.autoDispose<List<StorageItem>?>((ref) async {
  final api = ref.watch(engineApiProvider);
  return api?.storage();
});

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, this.initialTab = 0});

  /// M8c: `/settings/storage` opens the Storage tab ("Free up space" on a job paused for disk space).
  final int initialTab;

  @override
  Widget build(BuildContext context) => MacosScaffold(
    toolBar: const ToolBar(title: Text('Settings'), titleWidth: 200),
    children: [
      ContentArea(builder: (context, scroll) => SettingsView(scrollController: scroll, initialTab: initialTab)),
    ],
  );
}

class SettingsView extends ConsumerStatefulWidget {
  const SettingsView({super.key, this.scrollController, this.initialTab = 0});

  final ScrollController? scrollController;

  /// 0 General · 1 AI services · 2 Storage · 3 Advanced.
  final int initialTab;

  @override
  ConsumerState<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends ConsumerState<SettingsView> {
  final _keys = {for (final n in KeysStore.names) n: TextEditingController()};
  late final TextEditingController _engineDir;
  late final TextEditingController _uv;
  final Set<String> _clean = {};
  late int _tab = widget.initialTab;
  String? _cleaned;
  GpuSettings? _gpu;
  LifecycleSettings? _life;
  List<SeriesInfo>? _series; // the saved character voices (the voice library works by itself)

  @override
  void initState() {
    super.initState();
    final p = ref.read(prefsProvider);
    _engineDir = TextEditingController(text: p.engineDir ?? '');
    _uv = TextEditingController(text: p.uvPath ?? '');
    unawaited(_loadGpu());
    unawaited(_loadLife());
  }

  Future<void> _loadVoices() async {
    try {
      final s = await ref.read(engineApiProvider)?.listSeries();
      if (mounted && s != null) setState(() => _series = s);
    } on ApiError {
      // engine down: the line says nothing yet
    }
  }

  Future<void> _clearVoices() async {
    final withVoices = [for (final s in _series ?? const <SeriesInfo>[]) if (s.sizeBytes > 0) s];
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
        title: const Text('Clear saved voices?'),
        message: const Text('The next dub of each series collects its characters\' voices again. '
            'Dubbed videos are not touched.'),
        primaryButton: PushButton(
          key: const Key('confirm-clear-voices'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Clear'),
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
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    for (final s in withVoices) {
      try {
        await api.deleteSeries(s.id);
      } on ApiError {
        // already gone
      }
    }
    await _loadVoices();
  }

  Future<void> _loadLife() async {
    try {
      final l = await ref.read(engineApiProvider)?.lifecycle();
      if (mounted && l != null) setState(() => _life = l);
    } on ApiError {
      // engine down: the options stay hidden until it is back
    }
  }

  Future<void> _setLife({bool? resumeOnStart, bool? batteryPause}) async {
    try {
      final l = await ref.read(engineApiProvider)?.setLifecycle(resumeOnStart: resumeOnStart, batteryPause: batteryPause);
      if (mounted && l != null) setState(() => _life = l);
    } on ApiError {
      // shown as unchanged
    }
  }

  /// M8c: what Kodama does after a crash / restart and on a low battery (the engine keeps both settings).
  List<Widget> _whileRunning(MacosTypography t) {
    final l = _life;
    if (l == null) return const [];
    return [
      _title(t, 'While dubbing'),
      TickBox(
        key: const Key('resume-on-start'),
        value: l.resumeOnStart,
        onChanged: (v) => _setLife(resumeOnStart: v),
        label: Text('Resume automatically on start', style: t.body),
      ),
      const SizedBox(height: 3),
      Text('After a crash, a power cut or a restart, jobs go on from their last finished step. Off: they wait '
          'for Resume.', style: t.caption1),
      const SizedBox(height: 10),
      TickBox(
        key: const Key('battery-pause'),
        value: l.batteryPause,
        onChanged: (v) => _setLife(batteryPause: v),
        label: Text('Pause when the battery is below 20 % and not charging', style: t.body),
      ),
      const SizedBox(height: 3),
      Text('Work on ${PlatformWords.yourComputer} pauses and goes on when it is charging. A GPU run elsewhere '
          'keeps going.', style: t.caption1),
      const SizedBox(height: 3),
      Text('Closing the window keeps Kodama running while it dubs (${Platform.isWindows ? 'in the system tray' : 'in the menu bar'}), '
          'and your computer does not go to sleep by itself until the dub is done.', style: t.caption1),
      const SizedBox(height: 26),
    ];
  }

  Future<void> _loadGpu() async {
    try {
      final g = await ref.read(engineApiProvider)?.gpuSettings();
      if (mounted && g != null) setState(() => _gpu = g);
    } on ApiError {
      // engine down: the two options stay hidden until it is back
    }
  }

  Future<void> _setGpu({int? keepAfterMin, bool? warmupOnFix}) async {
    try {
      final g = await ref.read(engineApiProvider)?.setGpuSettings(keepAfterMin: keepAfterMin, warmupOnFix: warmupOnFix);
      if (mounted && g != null) setState(() => _gpu = g);
    } on ApiError {
      // shown as unchanged
    }
  }

  /// Settings → GPU: keep the GPU after a job, warm it up on the first fix (both off; they cost idle units).
  List<Widget> _gpuSpeed(MacosTypography t) {
    final g = _gpu;
    if (g == null) return const [];
    final cost = g.idleUnitsPer10Min == null ? '' : ' Costs about ${g.idleUnitsPer10Min!.toStringAsFixed(1)} Colab units '
        'for every 10 minutes it waits unused.';
    return [
      const SizedBox(height: 12),
      TickBox(
        key: const Key('keep-gpu'),
        value: g.keepAfterMin > 0,
        onChanged: (v) => _setGpu(keepAfterMin: v ? 10 : 0),
        label: Text('Keep the GPU ready for 10 min after a dub or re-dub', style: t.body),
      ),
      const SizedBox(height: 3),
      Text('A re-dub started within those 10 minutes skips the GPU setup.$cost', key: const Key('keep-gpu-cost'),
          style: t.caption1),
      const SizedBox(height: 10),
      TickBox(
        key: const Key('warmup-on-fix'),
        value: g.warmupOnFix,
        onChanged: (v) => _setGpu(warmupOnFix: v),
        label: Text('Get the GPU ready when I add the first fix', style: t.body),
      ),
      const SizedBox(height: 3),
      Text('Colab starts setting up while you review, so "Apply fixes" starts at once.$cost', style: t.caption1),
      const SizedBox(height: 16),
      GpuCacheSection(key: const Key('gpu-cache'), initial: g),
    ];
  }

  @override
  void dispose() {
    for (final c in _keys.values) {
      c.dispose();
    }
    _engineDir.dispose();
    _uv.dispose();
    super.dispose();
  }

  Future<void> _removeKey(String name) async {
    await ref.read(keysStoreProvider).write(name, null);
    ref.invalidate(keyHandoverProvider);
  }

  Future<void> _cleanup(List<StorageItem> items) async {
    final chosen = items.where((i) => _clean.contains(i.id)).toList();
    final total = chosen.fold<int>(0, (a, i) => a + i.bytes);
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
        title: const Text('Clean up?'),
        message: Text(
          'This deletes ${chosen.map((i) => i.label.toLowerCase()).join(', ')} '
          '(${bytesText(total)}). Dubbed videos are not touched. This cannot be undone.',
        ),
        primaryButton: PushButton(
          key: const Key('confirm-cleanup'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Clean up'),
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
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final freed = await api.cleanup(chosen.map((i) => i.id).toList());
      setState(() {
        _cleaned = 'Freed ${bytesText(freed)}.';
        _clean.clear();
      });
    } on ApiError catch (e) {
      setState(() => _cleaned = '${e.message} ${e.action}');
    }
    ref.invalidate(storageProvider);
  }

  static const tabs = ['General', 'AI services', 'Storage', 'Advanced'];
  static const tabKeys = ['tab-general', 'tab-ai', 'tab-storage', 'advanced'];

  void _go(int i) {
    setState(() => _tab = i);
    if (i == 3) unawaited(_loadVoices());
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final prefs = ref.watch(prefsProvider);
    final status = ref.watch(engineStatusProvider).value;
    final dev = ref.watch(runtimePathsProvider) == null; // a development build runs the repo's engine

    return ListView(
      controller: widget.scrollController,
      padding: const EdgeInsets.all(20),
      children: [
        Wrap(
          spacing: 16,
          runSpacing: 10,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _TabBar(labels: tabs, keys: tabKeys, selected: _tab, onSelect: _go),
            Wrap(spacing: 8, children: [
              AppButton(
                key: const Key('about'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => context.go('/settings/about'),
                child: const Text('About Kodama'),
              ),
              AppButton(
                key: const Key('rerun-setup'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => context.go('/setup'),
                child: const Text('Run setup again'),
              ),
            ]),
          ],
        ),
        const SizedBox(height: 20),
        ...switch (_tab) {
          0 => _general(t, prefs),
          1 => _ai(t, prefs),
          2 => [_title(t, 'Storage'), _storage(t, dev)],
          _ => _advancedTab(t, prefs, status, dev),
        },
      ],
    );
  }

  /// General: output folder + quality, review.
  List<Widget> _general(MacosTypography t, AppPrefs prefs) => [
        // ------------------------------------------------------------ appearance
        _title(t, 'Appearance'),
        Row(children: [
          SizedBox(width: KeyRow.labelWidth, child: Text('Theme', style: t.body)),
          const Flexible(child: AppearancePicker()),
        ]),
        const SizedBox(height: 4),
        Text('System follows your Mac\'s light or dark setting.', style: t.caption1),
        const SizedBox(height: 26),

        // ------------------------------------------------------------ output + quality
        _title(t, 'Output'),
        Row(
          children: [
            SizedBox(
              width: KeyRow.labelWidth,
              child: Text('Folder', style: t.body),
            ),
            Expanded(
              child: MacosTooltip(
                message: prefs.outputDir,
                child: Text(
                  prefs.outputDir,
                  key: const Key('settings-output'),
                  style: t.body,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(width: 10),
            AppButton(
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () async {
                final d = await ref.read(desktopProvider).pickFolder(initial: prefs.outputDir);
                if (d != null) await ref.read(prefsProvider.notifier).setOutputDir(d);
              },
              child: const Text('Change…'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            SizedBox(
              width: KeyRow.labelWidth,
              child: Text('Quality', style: t.body),
            ),
            Flexible(
              child: MacosPopupButton<String>(
                key: const Key('quality'),
                value: prefs.quality,
                onChanged: (v) => v == null ? null : ref.read(prefsProvider.notifier).setQuality(v),
                items: const [
                  MacosPopupMenuItem(value: 'fast', child: Text('Standard (faster)')),
                  MacosPopupMenuItem(value: 'high', child: Text('High (slower, uses more GPU time)')),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 26),

        // ------------------------------------------------------------ review
        _title(t, 'Review'),
        TickBox(
          key: const Key('show-ai-hints'),
          value: prefs.showAiHints,
          onChanged: (v) => ref.read(prefsProvider.notifier).setShowAiHints(v),
          label: Text('Show AI quality hints in the list', style: t.body),
        ),
        const SizedBox(height: 3),
        Text('Off: what the AI noticed about a line is shown only when you open Fix on that line.', style: t.caption1),
        const SizedBox(height: 26),
        ..._whileRunning(t),

      ];

  /// AI services: language models, then where voices are made (GPU order, GPU accounts, GPU options).
  List<Widget> _ai(MacosTypography t, AppPrefs prefs) => [
        _title(t, 'Language models'),
        Text(
          'Keys are kept only in ${PlatformWords.yourComputer}\'s ${PlatformWords.keyStore} and given to the engine in memory. '
          'A pasted key is saved once its Test works.',
          style: t.caption1,
        ),
        const SizedBox(height: 8),
        const KeychainNotice(),
        LlmSection(keys: _keys),
        const SizedBox(height: 26),
        _title(t, 'Where voices are made'),
        Text(
          'The first one is used; when it cannot run a job (no sign-in, no quota, no free GPU), '
          'the next one is tried.',
          style: t.caption1,
        ),
        const SizedBox(height: 10),
        _GpuOrder(prefs: prefs),
        const SizedBox(height: 12),
        TickBox(
          key: const Key('kaggle-parallel'),
          value: prefs.kaggleParallel,
          onChanged: (v) => ref.read(prefsProvider.notifier).setKaggleParallel(v),
          label: Text('Use Kaggle in parallel when the queue is long', style: t.body),
        ),
        const SizedBox(height: 3),
        Text(
          'When the wait for Colab is over about 30 min and Kaggle is set up and free, the next video runs on Kaggle '
          'at the same time. Short clips keep waiting for Colab.',
          style: t.caption1,
        ),
        ..._gpuSpeed(t),

        const SizedBox(height: 18),
        Text('GPU accounts', style: t.headline),
        const SizedBox(height: 8),
        KeyRow(name: 'kaggle', controller: _keys['kaggle']!, optional: true, onRemove: () => _removeKey('kaggle')),
        const ColabSignInPanel(),
      ];

  /// Advanced: the engine, saved voices, logs, development-only paths, reinstall, uninstall.
  List<Widget> _advancedTab(MacosTypography t, AppPrefs prefs, EngineStatus? status, bool dev) => [
        _title(t, 'Engine'),
        Row(
          children: [
            Expanded(child: Align(alignment: Alignment.centerLeft, child: EngineStatusDot(style: t.body))),
            AppButton(
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () => ref.read(engineSupervisorProvider).restart(),
              child: const Text('Restart engine'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: _info(t, 'Engine log', _home(p.join(appSupportDir(), 'logs', 'engine.log')))),
          TextBtn(
            key: const Key('engine-log-finder'),
            label: 'Show in ${PlatformWords.fileManager}',
            onPressed: () => ref.read(desktopProvider).showInFinder(p.join(appSupportDir(), 'logs', 'engine.log')),
          ),
        ]),
        _savedVoices(t),
        // the engine runs from a development copy (this repo, with uv): the bundled tools are not used
        if (EngineLaunch.findEngineDir(prefs.engineDir) case final dev?) ...[
          const SizedBox(height: 6),
          _info(t, 'Kodama\'s tools', 'Development copy: the engine runs from ${_home(dev)} with uv (Python and '
              'the speech tools in its own environment, ffmpeg from this computer).'),
        ] else if (ref.watch(runtimePathsProvider) case final rt?) ...[
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text('Kodama\'s tools, in ${_home(rt.root)}: Python, the engine with its speech and audio tools, '
                'ffmpeg, and the Colab and Kaggle command-line tools.', style: t.caption1),
          ),
          for (final (what, state) in rt.toolsStatus())
            KeyedSubtree(key: Key('tool-$what'), child: _info(t, what, state)),
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              key: const Key('reinstall-tools'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () => ref.read(engineSupervisorProvider).reinstall(),
              child: const Text('Reinstall Kodama\'s tools'),
            ),
          ),
        ],
        if (dev) ...[
          const SizedBox(height: 20),
          Text('Development', style: t.headline),
          const SizedBox(height: 4),
          Text(
            'Only in development builds: where the engine is and how it is started. Leave empty to find them automatically.',
            style: t.caption1,
          ),
          const SizedBox(height: 8),
          _pathRow(t, 'Engine folder', _engineDir, EngineLaunch.findEngineDir(prefs.engineDir) ?? 'not found'),
          _pathRow(t, 'uv', _uv, EngineLaunch.findUv(prefs.uvPath) ?? 'not found'),
          _info(t, 'Port', status?.connection != null ? '127.0.0.1:${status!.connection!.port}' : '-'),
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              key: const Key('save-engine'),
              controlSize: ControlSize.regular,
              onPressed: () async {
                await ref.read(prefsProvider.notifier).setEngine(engineDir: _engineDir.text, uvPath: _uv.text);
                await ref.read(engineSupervisorProvider).restart();
              },
              child: const Text('Save and restart engine'),
            ),
          ),
        ],
        const SizedBox(height: 20),
        _title(t, 'Uninstall'),
        Text('Remove Kodama from this ${Platform.isWindows ? 'PC' : 'Mac'}: its tools, data, keys and the copies '
            'it stored in your GPU accounts. Dubbed videos stay.', style: t.caption1),
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            key: const Key('uninstall'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: () => showUninstall(context, ref),
            child: const Text('Uninstall Kodama…'),
          ),
        ),
      ];

  Widget _storage(MacosTypography t, bool dev) {
    final st = ref.watch(storageProvider);
    // "Dubbed videos in the engine folder" is a development detail
    final items = st.value?.where((i) => dev || i.id != 'dubbed_videos').toList();
    if (items == null) {
      return Text(st.isLoading ? 'Measuring…' : 'Not available while the engine is not running.', style: t.caption1);
    }
    final total = items.fold<int>(0, (a, i) => a + i.bytes);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${bytesText(total)} in use', key: const Key('storage-total'), style: t.body),
        const SizedBox(height: 8),
        for (final i in items) _storageRow(t, i),
        const SizedBox(height: 6),
        Row(
          children: [
            AppButton(
              key: const Key('cleanup'),
              controlSize: ControlSize.regular,
              onPressed: _clean.isEmpty ? null : () => _cleanup(items),
              child: const Text('Clean up…'),
            ),
            const SizedBox(width: 10),
            if (_cleaned != null) Text(_cleaned!, key: const Key('cleaned'), style: t.caption1),
          ],
        ),
      ],
    );
  }

  /// One storage item: tick box + name + size on one line, what it is below. Items that are never
  /// cleaned have no box (a lock instead); empty ones cannot be ticked.
  Widget _storageRow(MacosTypography t, StorageItem i) {
    final can = i.canClean && i.bytes > 0;
    void toggle(bool v) => setState(() => v ? _clean.add(i.id) : _clean.remove(i.id));
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: i.canClean
                  ? TickBox(key: Key('clean-${i.id}'), value: _clean.contains(i.id), onChanged: can ? toggle : null)
                  : MacosTooltip(
                      message: 'Never cleaned up',
                      child: SizedBox(
                        width: 16,
                        child: MacosIcon(CupertinoIcons.lock_fill, size: 12, color: Brand.grey),
                      ),
                    ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: can ? () => toggle(!_clean.contains(i.id)) : null,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(i.label, style: t.body),
                    const SizedBox(height: 2),
                    Text(i.note, style: t.caption1.copyWith(color: Brand.grey)),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            SizedBox(
              width: 80,
              child: Text(bytesText(i.bytes), key: Key('size-${i.id}'), style: t.body, textAlign: TextAlign.right),
            ),
          ],
        ),
      ),
    );
  }

  Widget _title(MacosTypography t, String s, {Widget? trailing}) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      children: [
        Text(s, style: t.title2),
        const Spacer(),
        ?trailing,
      ],
    ),
  );

  static String _home(String path) {
    final h = Platform.environment['HOME'];
    return h != null && h.isNotEmpty && path.startsWith(h) ? '~${path.substring(h.length)}' : path;
  }

  Widget _savedVoices(MacosTypography t) {
    final total = (_series ?? const <SeriesInfo>[]).fold<int>(0, (a, s) => a + s.sizeBytes);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(_series == null ? 'Saved character voices: -' : 'Saved character voices: ${bytesText(total)}',
              key: const Key('saved-voices'), style: t.body),
          Text('·', style: t.body),
          AppButton(
            key: const Key('clear-voices'),
            controlSize: ControlSize.small,
            secondary: true,
            onPressed: total > 0 ? _clearVoices : null,
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }

  Widget _info(MacosTypography t, String k, String v) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      children: [
        SizedBox(width: 150, child: Text(k, style: t.body)),
        Expanded(child: Text(v, style: t.caption1)),
      ],
    ),
  );

  Widget _pathRow(MacosTypography t, String label, TextEditingController c, String found) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Row(
      children: [
        SizedBox(width: 150, child: Text(label, style: t.body)),
        SizedBox(
          width: 320,
          child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, controller: c, placeholder: 'automatic'),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text('→ $found', style: t.caption1, overflow: TextOverflow.ellipsis),
        ),
      ],
    ),
  );
}

/// The GPU providers in order. Ticked = used; the first ticked one is the default, the others are
/// tried in order when it cannot run a job. Each row shows its status: the last test, else the
/// engine's system scan.
class _GpuOrder extends ConsumerWidget {
  const _GpuOrder({required this.prefs});

  final AppPrefs prefs;

  static final names = {'local': 'This computer', 'colab': 'Google Colab', 'kaggle': 'Kaggle', 'manual': 'Manual'};
  static final desc = {
    'local': 'Voices are made on ${PlatformWords.thisComputer} itself (the voice tools are a one-time download).',
    'colab': 'Your Google account; runs by itself.',
    'kaggle': 'Your Kaggle account; runs by itself (about 30 free GPU hours a week).',
    'manual': 'You run the notebook yourself and bring back the results.',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = MacosTheme.of(context).typography;
    final order = prefs.gpuOrder;
    final sys = ref.watch(systemInfoProvider).value;
    // M7d: "This computer" only when the hardware check passes (else one line why, below the list)
    final localOk = sys?.localGpu?.ok ?? false;
    final off = allGpuProviders.where((p) => !order.contains(p) && (p != 'local' || localOk)).toList();
    final shown = [...order.where((p) => p != 'local' || localOk), ...off];
    final n = ref.read(prefsProvider.notifier);
    final tests = ref.watch(testResultsProvider);
    final scan = {
      for (final s in sys?.gpuProviders ?? const <ProviderStatus>[]) s.id: s,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (order.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: WarningLine('None is chosen: videos cannot be dubbed until you tick one (Manual always works). '
                '"Only English subtitles" still works.', key: Key('gpu-none')),
          ),
        for (final p in shown)
          Container(
            key: Key('gpu-row-$p'),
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
                    value: order.contains(p),
                    // M7d: every one can be switched off (then dubbing explains what to set up)
                    onChanged: (v) => n.setGpuOrder(v ? [...order, p] : order.where((x) => x != p).toList()),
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
                          if (order.contains(p))
                            Badge(
                              ordinal(order.indexOf(p) + 1),
                              Brand.grey,
                              key: Key('gpu-role-$p'),
                            )
                          else
                            Badge('Not used', Brand.grey),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(desc[p]!, style: t.caption1),
                      if (p == 'local')
                        const LocalGpuPanel()
                      else
                        _status(t, tests[p], scan[p], key: Key('gpu-status-$p')),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (order.indexOf(p) > 0)
                  IconBtn(
                      tooltip: 'Try this one earlier',
                      controlSize: ControlSize.small,
                      key: Key('gpu-up-$p'),
                      icon: CupertinoIcons.arrow_up,
                      onPressed: () => n.setGpuOrder(
                        [...order]
                          ..remove(p)
                          ..insert(order.indexOf(p) - 1, p),
                      ),
                    ),
                TestButton(p),
              ],
            ),
          ),
        if (!localOk && sys?.localGpu?.reason != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text('This computer: ${sys!.localGpu!.reason}',
                key: const Key('gpu-local-reason'), style: t.caption1.copyWith(color: Brand.grey)),
          ),
      ],
    );
  }

  static Widget _status(MacosTypography t, ProviderTest? test, ProviderStatus? scan, {Key? key}) {
    final (ok, text) = test != null
        ? (test.ok, test.ok ? test.message : '${test.message}${(test.action ?? '').isEmpty ? '' : '  ${test.action}'}')
        : scan == null
        ? (null, null)
        : (scan.status == 'ready', scan.status == 'ready' ? (scan.quota ?? scan.note ?? 'Ready') : (scan.message ?? 'Not set up'));
    if (text == null) return const SizedBox.shrink();
    return Padding(
      key: key,
      padding: const EdgeInsets.only(top: 3),
      child: ok! ? OkLine(text) : WarningLine(text),
    );
  }
}


/// Settings' tabs: plain words in a row; the selected one is tinted like the sidebar's selection.
class _TabBar extends StatelessWidget {
  const _TabBar({required this.labels, required this.keys, required this.selected, required this.onSelect});

  final List<String> labels, keys;
  final int selected;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Wrap(spacing: 4, runSpacing: 4, children: [
      for (final (i, l) in labels.indexed)
        GestureDetector(
          key: Key(keys[i]),
          behavior: HitTestBehavior.opaque,
          onTap: () => onSelect(i),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: BoxDecoration(
                color: i == selected ? Brand.sidebarTint.resolveFrom(context) : null,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(l,
                  style: t.body.copyWith(fontWeight: i == selected ? FontWeight.w600 : FontWeight.normal)),
            ),
          ),
        ),
    ]);
  }
}

import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:aidub_studio/core/ui/app_button.dart';
import 'package:path/path.dart' as p;

import '../../../core/ui/brand.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/desktop.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/tick_box.dart';
import '../../../core/permissions/permissions.dart';
import '../../../core/platform/notify.dart';
import '../../settings/presentation/keychain_notice.dart';
import '../../settings/presentation/llm_section.dart' show llmInfoProvider;
import '../../shell/engine_banner.dart';
import '../../shell/repair_notice.dart';
import '../application/queue_controller.dart';
import 'job_tile.dart';

const videoExtensions = {'.mkv', '.mp4', '.mov', '.webm', '.avi', '.m4v', '.ts', '.m2ts', '.wmv', '.flv'};
const gpuChoices = {'colab': 'Colab', 'kaggle': 'Kaggle', 'manual': 'Manual (notebook)'};

class QueueScreen extends StatelessWidget {
  const QueueScreen({super.key});

  @override
  Widget build(BuildContext context) => MacosScaffold(
    toolBar: const ToolBar(title: Text('Library'), titleWidth: 200),
    children: [ContentArea(builder: (context, scroll) => QueueView(scrollController: scroll))],
  );
}

/// Drop or pick videos → Dub; then every job with live progress. (No window chrome: testable alone.)
class QueueView extends ConsumerStatefulWidget {
  const QueueView({super.key, this.scrollController});

  final ScrollController? scrollController;

  @override
  ConsumerState<QueueView> createState() => _QueueViewState();
}

class _QueueViewState extends ConsumerState<QueueView> {
  final List<String> _staged = [];
  final _start = TextEditingController();
  final _duration = TextEditingController();
  bool _dragging = false;
  bool _clip = false;
  bool _busy = false;
  bool _showActive = true;
  bool _showFinished = true;
  String? _note;
  // M6: the series of each staged file (guessed by the engine; the user can change it)
  final Map<String, SeriesGuess> _guess = {};
  final Map<String, String> _chosen = {};
  String? _editing;
  String? _seriesPick;
  final _newSeries = TextEditingController();
  // M6b: what each staged file can be dubbed from (POST /v1/source); "Only English subtitles" mode
  final Map<String, SourceInfo> _source = {};
  final Set<String> _sourceFailed = {};
  bool _subsOnly = false;

  @override
  void dispose() {
    _start.dispose();
    _duration.dispose();
    _newSeries.dispose();
    super.dispose();
  }

  Future<void> _guessSeries(String file) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final g = await api.guessSeries(file);
      if (mounted) setState(() => _guess[file] = g);
    } on ApiError {
      // no guess: the engine recognises the series from the file name by itself
    }
  }

  Future<void> _checkSource(String file) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final s = await api.sourceInfo(file);
      if (mounted) setState(() => _source[file] = s);
    } on ApiError {
      if (mounted) setState(() => _sourceFailed.add(file)); // the job itself still says what is wrong
    }
  }

  /// Whether a staged file goes into this run (English-only videos cannot be dubbed; videos with English
  /// subtitles need no subtitles-only run). Unknown yet: it goes, and the engine decides.
  bool _usable(String f) {
    final s = _source[f];
    if (s == null) return true;
    return _subsOnly ? s.canSubtitle : s.canDub;
  }

  String? _seriesOf(String f) => _chosen[f] ?? _guess[f]?.series.name;

  static const _newChoice = '\u0000new';

  void _startEdit(String f) => setState(() {
        _editing = _editing == f ? null : f;
        final known = _guess[f]?.known.map((k) => k.name).toList() ?? const <String>[];
        final cur = _seriesOf(f);
        _seriesPick = cur != null && known.contains(cur) ? cur : _newChoice;
        _newSeries.text = _seriesPick == _newChoice ? (cur ?? '') : '';
      });

  void _confirmEdit(String f) => setState(() {
        final name = _seriesPick == _newChoice ? _newSeries.text.trim() : _seriesPick;
        if (name != null && name.isNotEmpty) _chosen[f] = name;
        _editing = null;
      });

  Future<void> _stage(Iterable<String> paths) async {
    final videos = paths.where((f) => videoExtensions.contains(p.extension(f).toLowerCase())).toList();
    final skipped = paths.length - videos.length;
    // M7d: a video in a folder macOS protects makes macOS ask once: say so first
    if (videos.any((v) => isProtectedPath(v)) && !await explainOnce(context, ref, Perm.folders)) {
      if (mounted) setState(() => _note = 'Not added. Add it again when you are ready, or move it to another folder.');
      return;
    }
    if (!mounted) return;
    setState(() {
      for (final v in videos) {
        if (!_staged.contains(v)) {
          _staged.add(v);
          _guessSeries(v);
          _checkSource(v);
        }
      }
      _note = skipped > 0 ? '$skipped file(s) skipped: not a video.' : null;
    });
  }

  Future<void> _pick() async => _stage(await ref.read(desktopProvider).pickVideos());

  Future<void> _pickOutput() async {
    final prefs = ref.read(prefsProvider);
    final dir = await ref.read(desktopProvider).pickFolder(initial: prefs.outputDir);
    if (dir != null) await ref.read(prefsProvider.notifier).setOutputDir(dir);
  }

  /// M7d: what must be set up before dubbing (no GPU provider, no language model), or null.
  String? _setupBlocker(AppPrefs prefs) {
    if (_subsOnly) return null;
    if (prefs.noGpu) {
      return 'Choose where voices are made first (Settings → Where voices are made; Manual always works). '
          '"Only English subtitles" works without it.';
    }
    final llm = ref.watch(llmInfoProvider).value;
    if (llm != null && !llm.anyReady) {
      return 'Set up a language model first (Settings → Language models): it writes the English script. '
          'Gemini and Groq give free keys.';
    }
    return null;
  }

  Future<void> _dub() async {
    final prefs = ref.read(prefsProvider);
    double? duration;
    if (_clip) {
      duration = clipLength(_start.text, _duration.text);
      if (duration == null) {
        setState(() => _note = 'For a clip, give a start (e.g. 1:45) and an end time (e.g. 3:45) or a length in '
            'seconds (e.g. 120).');
        return;
      }
    }
    setState(() => _busy = true);
    final options = JobOptions(
      gpu: prefs.gpu,
      gpuFallback: prefs.fallback,
      quality: prefs.quality,
      start: _clip ? _start.text.trim() : null,
      duration: duration,
      subtitlesOnly: _subsOnly,
      kaggleParallel: prefs.kaggleParallel,
    );
    final groups = <String?, List<String>>{};
    for (final f in _staged.where(_usable)) {
      groups.putIfAbsent(_seriesOf(f), () => []).add(f); // one request per series
    }
    final done = <String>[];
    for (final e in groups.entries) {
      final ok = await ref
          .read(queueProvider.notifier)
          .addFiles(e.value, outputDir: prefs.outputDir, options: options.withSeries(e.key));
      if (!ok) break;
      done.addAll(e.value);
    }
    if (!mounted) return;
    // M7d: once per install, right after the first dub starts (Kodama's screen, then macOS's question; a refusal
    // only turns notifications off)
    if (done.isNotEmpty) unawaited(askNotificationsOnce(context, ref));
    setState(() {
      _busy = false;
      _staged.removeWhere(done.contains);
      for (final f in done) {
        _guess.remove(f);
        _chosen.remove(f);
        _source.remove(f);
        _sourceFailed.remove(f);
      }
      if (_editing != null && done.contains(_editing)) _editing = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(queueProvider);
    final prefs = ref.watch(prefsProvider);
    final t = MacosTheme.of(context).typography;
    final active = q.jobs.where((v) => !v.job.isFinished).toList();
    final finished = q.jobs.where((v) => v.job.isFinished).toList();

    return DropTarget(
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (d) {
        setState(() => _dragging = false);
        _stage(d.files.map((f) => f.path));
      },
      child: ListView(
        controller: widget.scrollController,
        padding: const EdgeInsets.all(20),
        children: [
          const EngineBanner(),
          const KeychainNotice(inLibrary: true),
          const RepairNotice(),
          _dropZone(t),
          if (_note != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_note!, style: t.caption1),
            ),
          if (_staged.isNotEmpty) _stagedPanel(t, prefs, q.connected),
          const SizedBox(height: 12),
          Row(
            children: [
              Text('Dubbed videos go to ', style: t.body),
              Expanded(
                child: MacosTooltip(
                  message: prefs.outputDir,
                  child: Text(
                    _short(prefs.outputDir),
                    key: const Key('output-dir'),
                    style: t.body.copyWith(fontWeight: FontWeight.w600),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              AppButton(
                key: const Key('choose-output'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: _pickOutput,
                child: const Text('Change…'),
              ),
            ],
          ),
          if (q.lastError != null) _requestError(t, q.lastError!),
          const SizedBox(height: 16),
          if (q.jobs.isEmpty && _staged.isEmpty)
            _emptyState(t, q.connected || !(ref.watch(engineStatusProvider).value?.phase.isStarting ?? true))
          else ...[
            _section(
              t,
              'In progress',
              active.length,
              _showActive,
              () => setState(() => _showActive = !_showActive),
              key: const Key('section-active'),
            ),
            if (_showActive)
              if (active.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text('Nothing is running.', style: t.caption1),
                )
              else
                for (final v in active) JobTile(v, key: ValueKey(v.job.id)),
            const SizedBox(height: 8),
            _section(
              t,
              'Finished',
              finished.length,
              _showFinished,
              () => setState(() => _showFinished = !_showFinished),
              key: const Key('section-finished'),
              trailing: finished.isEmpty
                  ? null
                  : AppButton(
                      key: const Key('clear-finished'),
                      controlSize: ControlSize.small,
                      secondary: true,
                      onPressed: () => ref.read(queueProvider.notifier).clearFinished(),
                      child: const Text('Clear finished'),
                    ),
            ),
            if (_showFinished)
              for (final v in finished) JobTile(v, key: ValueKey(v.job.id)),
          ],
        ],
      ),
    );
  }

  static String _short(String path) {
    final home = Platform.environment['HOME'];
    return home != null && path.startsWith(home) ? '~${path.substring(home.length)}' : path;
  }

  Widget _section(
    MacosTypography t,
    String title,
    int count,
    bool open,
    VoidCallback toggle, {
    Key? key,
    Widget? trailing,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: [
        GestureDetector(
          key: key,
          behavior: HitTestBehavior.opaque,
          onTap: toggle,
          child: Row(
            children: [
              MacosIcon(open ? CupertinoIcons.chevron_down : CupertinoIcons.chevron_right, size: 12),
              const SizedBox(width: 6),
              Text('$title ($count)', style: t.title3),
            ],
          ),
        ),
        const Spacer(),
        ?trailing,
      ],
    ),
  );

  /// First run: what the app does, in three steps.
  Widget _emptyState(MacosTypography t, bool connected) => Container(
    key: const Key('empty-state'),
    padding: const EdgeInsets.all(20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Dub your first video', style: t.title2),
        const SizedBox(height: 10),
        for (final (i, line) in [
          'Drop a video above (MKV, MP4, MOV…), or choose one.',
          'Press Dub. Each character keeps their voice and emotion, in English.',
          'Find the dubbed video in your output folder. You can close the window meanwhile: work on the GPU goes on.',
        ].indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text('${i + 1}.  $line', style: t.body),
          ),
        if (!connected) ...[const SizedBox(height: 8), Text('The engine is starting…', style: t.caption1)],
      ],
    ),
  );

  Widget _dropZone(MacosTypography t) => GestureDetector(
    onTap: _pick,
    child: Container(
      key: const Key('drop-zone'),
      height: 110,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        color: _dragging ? Brand.vermilion.withValues(alpha: 0.12) : null,
        border: Border.all(
          color: _dragging ? Brand.vermilion : CupertinoColors.systemGrey,
          width: _dragging ? 2 : 1,
        ),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const MacosIcon(CupertinoIcons.film, size: 28),
            const SizedBox(height: 6),
            Text('Drop videos here', style: t.headline),
            const SizedBox(height: 4),
            AppButton(
              key: const Key('add-videos'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: _pick,
              child: const Text('Choose videos…'),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _stagedPanel(MacosTypography t, AppPrefs prefs, bool connected) => Container(
    margin: const EdgeInsets.only(top: 12),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: CupertinoColors.systemGrey4),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text('Any language → English for now', key: const Key('any-language'), style: t.caption1),
        ),
        for (final (i, f) in _staged.indexed) ...[
          Row(
            children: [
              Expanded(
                child: Text(p.basename(f), style: t.body, overflow: TextOverflow.ellipsis),
              ),
              IconBtn(
                icon: CupertinoIcons.xmark_circle,
                tooltip: 'Remove from the list',
                controlSize: ControlSize.small,
                onPressed: () => setState(() => _staged.remove(f)),
              ),
            ],
          ),
          _sourceLine(t, i, f),
          _seriesLine(t, i, f),
          if (_editing == f) _seriesEditor(t, f),
        ],
        if (_setupBlocker(prefs) case final why?) ...[
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            WarningLine(why, key: const Key('setup-blocker')),
            AppButton(
              key: const Key('open-settings'),
              controlSize: ControlSize.small,
              secondary: true,
              onPressed: () => context.go('/settings'),
              child: const Text('Open Settings'),
            ),
          ]),
        ],
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Wrap(
                spacing: 16,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TickBox(
                    key: const Key('subs-only'),
                    value: _subsOnly,
                    onChanged: (v) => setState(() => _subsOnly = v),
                    label: Text('Only English subtitles (no dub)', style: t.body),
                  ),
                  if (!_subsOnly)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('Dub on ', style: t.body),
                      MacosPopupButton<String>(
                        key: const Key('gpu-choice'),
                        value: prefs.gpu,
                        onChanged: (v) => v == null ? null : ref.read(prefsProvider.notifier).setGpu(v),
                        items: [
                          for (final e in gpuChoices.entries) MacosPopupMenuItem(value: e.key, child: Text(e.value)),
                        ],
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TickBox(
                        key: const Key('only-clip'),
                        value: _clip,
                        onChanged: (v) => setState(() => _clip = v),
                        label: Text('Only a clip', style: t.body),
                      ),
                      if (_clip) ...[
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 80,
                          child: MacosTextField(
                            key: const Key('clip-start'),
                            controller: _start,
                            placeholder: 'start 1:45',
                          ),
                        ),
                        const SizedBox(width: 6),
                        SizedBox(
                          width: 124,
                          child: MacosTextField(
                            key: const Key('clip-duration'),
                            controller: _duration,
                            placeholder: 'end 3:45 or 120 s',
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            AppButton(
              key: const Key('dub'),
              controlSize: ControlSize.large,
              onPressed: connected && !_busy && _staged.any(_usable) && _setupBlocker(ref.watch(prefsProvider)) == null
                  ? _dub
                  : null,
              child: Text(_actionLabel()),
            ),
          ],
        ),
      ],
    ),
  );

  String _actionLabel() {
    final n = _staged.where(_usable).length;
    if (_subsOnly) return n <= 1 ? 'Make subtitles' : 'Make subtitles for $n videos';
    return n <= 1 ? 'Dub' : 'Dub $n videos';
  }

  /// "Japanese audio · English subtitles", what may make it weaker, and why it cannot be dubbed.
  Widget _sourceLine(MacosTypography t, int i, String f) {
    final s = _source[f];
    final grey = t.caption1.copyWith(color: CupertinoColors.secondaryLabel.resolveFrom(context));
    final String text;
    if (s != null) {
      text = s.summary;
    } else if (_sourceFailed.contains(f)) {
      text = 'Tracks: checked when the job starts';
    } else {
      text = 'Checking the audio and subtitles…';
    }
    final blocked = s != null && !_usable(f);
    return Padding(
      padding: const EdgeInsets.only(left: 12, bottom: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, key: Key('source-$i'), style: t.caption1),
          if (s?.note != null && !blocked) Text(s!.note!, key: Key('source-note-$i'), style: grey),
          if (blocked)
            Text(
              _subsOnly
                  ? 'Skipped: it already has English subtitles.'
                  : '${s.reason ?? 'It cannot be dubbed.'}${s.canSubtitle ? ' Tick "Only English subtitles" for that.' : ''}',
              key: Key('source-block-$i'),
              style: t.caption1.copyWith(color: CupertinoColors.systemOrange.resolveFrom(context)),
            ),
        ],
      ),
    );
  }

  Widget _seriesLine(MacosTypography t, int i, String f) {
    final g = _guess[f];
    final name = _seriesOf(f);
    final how = _chosen.containsKey(f)
        ? (g?.known.any((k) => k.name == name) ?? false ? 'chosen by you' : 'a new series')
        : g?.how ?? '';
    return Padding(
      padding: const EdgeInsets.only(left: 12, bottom: 4),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            name == null ? 'Series: recognised when the dub starts' : 'Series: $name${how.isEmpty ? '' : ' · $how'}',
            key: Key('series-$i'),
            style: t.caption1,
          ),
          if (g != null)
            AppButton(
              key: Key('series-change-$i'),
              controlSize: ControlSize.small,
              secondary: true,
              onPressed: () => _startEdit(f),
              child: const Text('Change'),
            ),
        ],
      ),
    );
  }

  Widget _seriesEditor(MacosTypography t, String f) {
    final known = _guess[f]?.known ?? const <SeriesRef>[];
    return Padding(
      padding: const EdgeInsets.only(left: 12, bottom: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          MacosPopupButton<String>(
            key: const Key('series-pick'),
            value: _seriesPick,
            onChanged: (v) => setState(() => _seriesPick = v),
            items: [
              for (final k in known) MacosPopupMenuItem(value: k.name, child: Text(k.name)),
              const MacosPopupMenuItem(value: _newChoice, child: Text('New series')),
            ],
          ),
          if (_seriesPick == _newChoice)
            SizedBox(
              width: 200,
              child: MacosTextField(key: const Key('series-new'), controller: _newSeries, placeholder: 'Series name'),
            ),
          AppButton(
            key: const Key('series-ok'),
            controlSize: ControlSize.small,
            onPressed: () => _confirmEdit(f),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Widget _requestError(MacosTypography t, ApiError e) => Stack(
    key: const Key('request-error'),
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: ErrorPanel(message: e.message, action: e.action),
      ),
      Positioned(
        right: 2,
        top: 10,
        child: IconBtn(
          icon: CupertinoIcons.xmark,
          tooltip: 'Dismiss',
          controlSize: ControlSize.small,
          onPressed: ref.read(queueProvider.notifier).dismissError,
        ),
      ),
    ],
  );

}

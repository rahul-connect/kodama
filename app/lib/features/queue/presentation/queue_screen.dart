import '../../voices/style_sheet.dart';
import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';
import 'package:path/path.dart' as p;

import '../../../core/ui/brand.dart';
import '../../../core/api/models.dart';
import '../../../core/api/engine_api.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/desktop.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/tick_box.dart';
import '../../../core/ui/near_tooltip.dart';
import '../../../core/ui/app_alert.dart';
import '../../../core/permissions/permissions.dart';
import '../../../core/platform/notify.dart';
import '../../settings/presentation/keychain_notice.dart';
import '../../settings/presentation/llm_section.dart' show llmInfoProvider;
import '../../shell/engine_banner.dart';
import '../../shell/repair_notice.dart';
import '../../setup/application/setup_gaps.dart';
import '../../setup/presentation/finish_setup_banner.dart';
import '../application/queue_controller.dart';
import 'job_tile.dart';

const videoExtensions = {'.mkv', '.mp4', '.mov', '.webm', '.avi', '.m4v', '.ts', '.m2ts', '.wmv', '.flv'};
const gpuChoices = {'colab': 'Colab', 'kaggle': 'Kaggle', 'manual': 'Colab in browser (manual)'};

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
  // per video: "Whole video / Only a clip" (start + end or seconds) and "Dub / Only English subtitles"
  final Set<String> _clipOn = {};
  final Map<String, TextEditingController> _startC = {};
  final Map<String, TextEditingController> _endC = {};
  final Set<String> _subs = {};
  final Set<String> _off = {}; // rows the user unticked
  final Set<String> _englishOk = {}; // "This video already has English audio. Dub anyway?" → yes
  // the pre-flight estimate of the list (POST /v1/estimate), per row and in total
  final Map<String, VideoEstimate> _rowEst = {};
  BatchEstimate? _total;
  Timer? _estTimer;
  int _estRun = 0;
  bool _dragging = false;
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
  // M8b: the user's choices per file on the card (audio track, spoken language, "Dub anyway")
  final Map<String, int> _track = {};
  final Map<String, String> _lang = {};
  final Set<String> _force = {};
  final Set<String> _reconnected = {};
  // the list is kept in the engine's job database (GET / PUT /v1/drafts): restored once, saved after every change
  bool _restored = false;
  final Set<String> _missing = {}; // moved or deleted: "File not found"
  final Set<String> _anywayPending = {}; // "Dub anyway" saved; which kind is known once the source is checked
  Timer? _saveTimer;
  EngineApi? _saveApi;

  @override
  void initState() {
    super.initState();
    ref.listenManual(engineApiProvider, (_, api) {
      if (api != null) _connected(api);
    }, fireImmediately: true);
  }

  /// An engine (first, or after a restart): restore the saved list once, afterwards hand it the current one.
  Future<void> _connected(EngineApi api) async {
    if (_restored) return _saveNow(api);
    List<VideoDraft> saved;
    try {
      saved = await api.drafts();
    } on ApiError {
      return; // tried again with the next engine
    }
    if (!mounted || _restored) return;
    final added = [..._staged]; // added while the list was loading: after the saved ones
    setState(() {
      _staged
        ..clear()
        ..addAll([for (final d in saved) d.file, ...added.where((f) => !saved.any((d) => d.file == f))]);
      for (final d in saved) {
        _apply(d);
      }
    });
    _restored = true;
    for (final d in saved) {
      if (d.exists) {
        _guessSeries(d.file);
        _restoreSource(d.file);
      }
    }
    if (added.isNotEmpty) _saveNow(api);
    _estimateSoon();
  }

  /// A saved row's choices back on the row.
  void _apply(VideoDraft d) {
    final f = d.file;
    if (!d.exists) _missing.add(f);
    if (!d.ticked) _off.add(f);
    if (d.clipStart != null) {
      _clipOn.add(f);
      _ctl(_startC, f).text = d.clipStart!;
      _ctl(_endC, f).text = d.clipEnd ?? '';
    }
    if (d.subtitlesOnly) _subs.add(f);
    if (d.language != null) _lang[f] = d.language!;
    if (d.audioTrack != null) _track[f] = d.audioTrack!;
    if (d.series != null) _chosen[f] = d.series!;
    if (d.dubAnyway) _anywayPending.add(f);
  }

  Future<void> _restoreSource(String f) async {
    await _checkSource(f);
    if (!mounted || _source[f] == null) return;
    if (_anywayPending.remove(f)) {
      setState(() => _hasEnglishAudio(f) ? _englishOk.add(f) : _force.add(f));
    }
    if (_track[f] != null || _lang[f] != null || _force.contains(f)) await _replan(f);
  }

  List<VideoDraft> get _drafts => [
        for (final f in _staged)
          VideoDraft(
            f,
            ticked: !_off.contains(f),
            clipStart: _clipOn.contains(f) ? _ctl(_startC, f).text : null,
            clipEnd: _clipOn.contains(f) ? _ctl(_endC, f).text : null,
            subtitlesOnly: _subs.contains(f),
            language: _lang[f],
            audioTrack: _track[f],
            series: _chosen[f],
            dubAnyway: _force.contains(f) || _englishOk.contains(f) || _anywayPending.contains(f),
          ),
      ];

  void _saveSoon() {
    if (!_restored) return;
    _saveApi = ref.read(engineApiProvider);
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 300), () => _saveNow(_saveApi));
  }

  Future<void> _saveNow(EngineApi? api) async {
    _saveTimer?.cancel();
    if (api == null || !_restored) return;
    try {
      await api.putDrafts(_drafts);
    } on ApiError {
      // saved again with the next change or the next engine
    }
  }

  @override
  void dispose() {
    if (_saveTimer?.isActive ?? false) _saveNow(_saveApi); // leaving the screen: nothing typed is lost
    for (final c in [..._startC.values, ..._endC.values]) {
      c.dispose();
    }
    _estTimer?.cancel();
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
      _estimateSoon();
      final tag = s.kodamaJob;
      if (tag != null && tag.known && !tag.isOutput) await _reconnect(file, tag);
    } on ApiError {
      if (mounted) setState(() => _sourceFailed.add(file)); // the job itself still says what is wrong
    }
  }

  /// M8b: a dropped / chosen Kodama dub (its hidden job tag) is connected to its job again: the job's output is
  /// now this file, so Watch & review and Fix work.
  Future<void> _reconnect(String file, TaggedDub tag) async {
    await ref.read(queueProvider.notifier).locate(tag.id, file);
    if (mounted) setState(() => _reconnected.add(file));
  }

  /// The user changed the track, the language or pressed "Dub anyway": plan again (no new detection).
  Future<void> _replan(String file) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final s = await api.sourceInfo(file,
          audioTrack: _track[file], language: _lang[file], force: _force.contains(file));
      if (mounted) setState(() => _source[file] = s);
    } on ApiError {
      // the old plan stays; the job decides when it starts
    }
  }

  /// The video already has an English audio track next to the one Kodama dubs from (e.g. Japanese + English).
  bool _hasEnglishAudio(String f) {
    final s = _source[f];
    if (s == null || _subs.contains(f) || !s.canDub) return false;
    return s.dubbedTrack?.language != 'en' && s.audio.any((a) => a.language == 'en');
  }

  /// "Dub anyway" is still open for this row: an English-only video, or one with an English track already.
  bool _asksDubAnyway(String f) {
    final s = _source[f];
    if (s == null || _subs.contains(f)) return false;
    if (_hasEnglishAudio(f)) return !_englishOk.contains(f);
    return !s.canDub && s.canForce && !_force.contains(f);
  }

  /// Whether this row can go into the run at all (English-only videos only after "Dub anyway"; videos with
  /// English subtitles need no subtitles-only run). Unknown yet: it can, and the engine decides.
  bool _possible(String f) {
    final s = _source[f];
    if (s == null) return true;
    if (s.kodamaJob?.known ?? false) return false; // a Kodama dub of a job in the Library: nothing to dub
    return _subs.contains(f) ? s.canSubtitle : s.canDub && !_asksDubAnyway(f);
  }

  /// The row is ticked: it goes into this run.
  bool _usable(String f) => !_missing.contains(f) && _possible(f) && !_off.contains(f);

  TextEditingController _ctl(Map<String, TextEditingController> m, String f) =>
      m.putIfAbsent(f, () => TextEditingController()..addListener(_estimateSoon));

  /// The row's clip as (start, seconds); null for the whole video or a clip not filled in correctly yet.
  (String, double)? _clipOf(String f) {
    if (!_clipOn.contains(f)) return null;
    final st = _ctl(_startC, f).text.trim();
    final d = clipLength(st, _ctl(_endC, f).text);
    return d == null ? null : (st, d);
  }

  /// A change on the list: save it and ask the engine for the estimate a moment after the last change.
  void _estimateSoon() {
    _saveSoon();
    _estTimer?.cancel();
    _estTimer = Timer(const Duration(milliseconds: 350), _estimate);
  }

  Future<void> _estimate() async {
    final api = ref.read(engineApiProvider);
    final files = _staged.where(_usable).toList();
    final run = ++_estRun;
    if (api == null || files.isEmpty) {
      if (mounted) setState(() => _total = null);
      return;
    }
    final req = [
      for (final f in files)
        if (_clipOf(f) case final c?)
          EstimateRequest(f, start: c.$1, duration: c.$2, subtitlesOnly: _subs.contains(f))
        else
          EstimateRequest(f, subtitlesOnly: _subs.contains(f)),
    ];
    try {
      final e = await api.estimateVideos(req, gpu: ref.read(prefsProvider).gpu);
      if (!mounted || run != _estRun) return;
      setState(() {
        _total = e;
        for (final v in e.videos) {
          _rowEst[v.file] = v;
        }
      });
    } on ApiError {
      // no estimate: the job's own pre-flight still runs when it starts
    }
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
        _estimateSoon();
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
    _estimateSoon();
  }

  Future<void> _pick() async => _stage(await ref.read(desktopProvider).pickVideos());

  Future<void> _pickOutput() async {
    final prefs = ref.read(prefsProvider);
    final dir = await ref.read(desktopProvider).pickFolder(initial: prefs.outputDir);
    if (dir != null) await ref.read(prefsProvider.notifier).setOutputDir(dir);
  }

  /// M7d: what must be set up before dubbing (no GPU provider, no language model), or null.
  String? _setupBlocker(AppPrefs prefs) {
    final gaps = ref.watch(setupGapsProvider);
    final voices = _staged.any((f) => _usable(f) && !_subs.contains(f));
    // v1.0.3: "Only English subtitles" needs only a language model; a dub needs that and a GPU that can run
    if (!voices) return gaps?.llm ?? false ? 'Add a language model key first: it writes the English subtitles.' : null;
    if (gaps != null && !gaps.complete) {
      return 'Finish setup to dub: ${gaps.missing} ${gaps.llm && gaps.gpu ? 'are' : 'is'} missing.'
          '${gaps.llm ? '' : ' "Only English subtitles" works already.'}';
    }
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
    final bad = _staged.where(_usable).where((f) => _clipOn.contains(f) && _clipOf(f) == null).toList();
    if (bad.isNotEmpty) {
      setState(() => _note = 'For a clip of ${cleanTitle(p.basenameWithoutExtension(bad.first))}, give a start '
          '(e.g. 1:45) and an end time (e.g. 3:45) or a length in seconds (e.g. 120).');
      return;
    }
    if (!await _confirmLarge() || !mounted) return;
    setState(() => _busy = true);
    // one request per series, clip, mode and choice of track / language / Dub anyway
    final groups = <String, (JobOptions, List<String>)>{};
    for (final f in _staged.where(_usable)) {
      final c = _clipOf(f);
      final o = JobOptions(
        gpu: prefs.gpu,
        gpuFallback: prefs.fallback,
        quality: prefs.quality,
        start: c?.$1,
        duration: c?.$2,
        subtitlesOnly: _subs.contains(f),
        kaggleParallel: prefs.kaggleParallel,
      ).withSeries(_seriesOf(f)).forVideo(
          audioTrack: _track[f], sourceLanguage: _lang[f], dubAnyway: _force.contains(f));
      final k = '${o.series}|${o.audioTrack}|${o.sourceLanguage}|${o.dubAnyway}|${o.start}|${o.duration}|${o.subtitlesOnly}';
      groups.putIfAbsent(k, () => (o, [])).$2.add(f);
    }
    final done = <String>[];
    for (final (o, files) in groups.values) {
      final ok = await ref.read(queueProvider.notifier).addFiles(files, outputDir: prefs.outputDir, options: o);
      if (!ok) break;
      done.addAll(files);
    }
    if (!mounted) return;
    // M7d: once per install, right after the first dub starts (Kodama's screen, then macOS's question; a refusal
    // only turns notifications off)
    if (done.isNotEmpty) unawaited(askNotificationsOnce(context, ref));
    setState(() {
      _busy = false;
      _staged.removeWhere(done.contains);
      for (final f in done) {
        _forget(f);
        _guess.remove(f);
        _chosen.remove(f);
        _source.remove(f);
        _sourceFailed.remove(f);
        _track.remove(f);
        _lang.remove(f);
        _force.remove(f);
      }
      if (_editing != null && done.contains(_editing)) _editing = null;
    });
    _estimateSoon();
  }

  /// A row left the list: drop its per-video choices.
  void _forget(String f) {
    _clipOn.remove(f);
    _startC.remove(f)?.dispose();
    _endC.remove(f)?.dispose();
    _subs.remove(f);
    _off.remove(f);
    _englishOk.remove(f);
    _rowEst.remove(f);
    _missing.remove(f);
    _anywayPending.remove(f);
  }

  void _remove(String f) {
    setState(() {
      _staged.remove(f);
      _forget(f);
    });
    _estimateSoon();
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
          const FinishSetupBanner(),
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
          color: _dragging ? Brand.vermilion : Brand.grey,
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
          if (i > 0) Container(height: 1, margin: const EdgeInsets.symmetric(vertical: 7), color: Brand.border),
          _titleRow(t, i, f),
          if (_missing.contains(f))
            _missingLine(t, i, f)
          else ...[
            if (!(_source[f]?.kodamaJob?.known ?? false)) _optionsLine(t, i, f),
            _sourceLine(t, i, f),
            if (!(_source[f]?.kodamaJob?.known ?? false)) _seriesLine(t, i, f),
          ],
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
              onPressed: () => context.go('/setup?step=${ref.read(setupGapsProvider)?.firstStep ?? 2}'),
              child: const Text('Finish setup'),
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
                  if (_staged.any((f) => _usable(f) && !_subs.contains(f)))
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('Dub on ', style: t.body),
                        MacosPopupButton<String>(
                          key: const Key('gpu-choice'),
                          value: prefs.gpu,
                          onChanged: (v) {
                            if (v == null) return;
                            ref.read(prefsProvider.notifier).setGpu(v);
                            _estimateSoon();
                          },
                          items: [
                            for (final e in gpuChoices.entries) MacosPopupMenuItem(value: e.key, child: Text(e.value)),
                          ],
                        ),
                      ],
                    ),
                  if (_total != null && _staged.any(_usable))
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_totalText(_total!), key: const Key('total-estimate'),
                            style: t.body.copyWith(color: _total!.large ? Brand.warningText : null)),
                        if (_total!.llmNote case final n?)
                          Text(n, key: const Key('llm-note'), style: t.caption1.copyWith(color: Brand.warningText)),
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

  /// The total; a large batch also says its share of the month ("18.2 Colab units · about 18% of this month's 100").
  String _totalText(BatchEstimate e) {
    final share = e.shareText;
    if (!e.large || share == null) return e.text;
    return '${e.text.replaceFirst(' · fits today\'s limit', '')} · $share';
  }

  /// A large batch (more than 10 Colab units or 10 % of the month): ask once before dubbing.
  Future<bool> _confirmLarge() async {
    final e = _total;
    if (e == null || !e.large) return true;
    final pct = e.unitsShare == null ? null : (e.unitsShare! * 100).round();
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (c) => AppAlertDialog(
        appIcon: const KodamaMark(size: 56),
        title: const Text('A large batch'),
        message: Text(
          pct == null
              ? 'This uses about ${e.colabUnits?.toStringAsFixed(1) ?? 'many'} Colab units. Dub anyway?'
              : 'This uses about $pct% of your monthly Colab units. Dub anyway?',
          key: const Key('large-question'),
          textAlign: TextAlign.center,
        ),
        primaryButton: PushButton(
          key: const Key('large-dub'),
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(c).pop(true),
          child: const Text('Dub anyway'),
        ),
        secondaryButton: PushButton(
          key: const Key('large-cancel'),
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(c).pop(false),
          child: const Text('Cancel'),
        ),
      ),
    );
    return ok ?? false;
  }

  String _actionLabel() {
    final n = _staged.where(_usable).length;
    if (n > 0 && _staged.where(_usable).every(_subs.contains)) {
      return n <= 1 ? 'Make subtitles' : 'Make subtitles for $n videos';
    }
    return n <= 1 ? 'Dub' : 'Dub $n videos';
  }

  /// ☑ "Tomb Raider King · S01E12" (the file name on hover) ✕. The tick says whether the row goes into this run;
  /// a row that asks "Dub anyway?" is unticked until the user says yes.
  Widget _titleRow(MacosTypography t, int i, String f) {
    final tagged = (_source[f]?.kodamaJob?.known ?? false) || _missing.contains(f);
    var title = cleanTitle(p.basenameWithoutExtension(f));
    if (title.isEmpty) title = p.basename(f);
    return Row(
      children: [
        if (!tagged)
          TickBox(
            key: Key('include-$i'),
            value: _usable(f),
            onChanged: (v) {
              setState(() {
                if (v && _asksDubAnyway(f)) {
                  _dubAnyway(f);
                } else if (v) {
                  _off.remove(f);
                } else {
                  _off.add(f);
                }
              });
              _estimateSoon();
            },
          ),
        if (!tagged) const SizedBox(width: 6),
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: NearTooltip(
              message: p.basename(f),
              child: Text(title, key: Key('staged-title-$i'), style: t.body.copyWith(fontWeight: FontWeight.w600),
                  overflow: TextOverflow.ellipsis),
            ),
          ),
        ),
        IconBtn(
          icon: CupertinoIcons.xmark_circle,
          tooltip: 'Remove from the list',
          controlSize: ControlSize.small,
          onPressed: () => _remove(f),
        ),
      ],
    );
  }

  /// The file was moved or deleted since it was added.
  Widget _missingLine(MacosTypography t, int i, String f) => Padding(
        padding: const EdgeInsets.only(left: 12, top: 2, bottom: 4),
        child: Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          WarningLine('File not found. It was moved or deleted.', key: Key('missing-$i')),
          AppButton(
            key: Key('missing-remove-$i'),
            controlSize: ControlSize.small,
            secondary: true,
            onPressed: () => _remove(f),
            child: const Text('Remove'),
          ),
        ]),
      );

  /// The user said "Dub anyway" (an English-only video: planned again with `force`).
  void _dubAnyway(String f) {
    _off.remove(f);
    if (_hasEnglishAudio(f)) {
      _englishOk.add(f);
    } else {
      _force.add(f);
      _replan(f);
    }
  }

  /// [Whole video ▾] [start] [end] [Dub ▾] · "About 9 min GPU · 0.3 Colab units"
  Widget _optionsLine(MacosTypography t, int i, String f) {
    final clip = _clipOn.contains(f);
    final est = _rowEst[f];
    final grey = t.caption1.copyWith(color: Brand.grey);
    return Padding(
      padding: const EdgeInsets.only(left: 12, top: 2, bottom: 2),
      child: Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
        MenuPick<String>(
          key: Key('clip-$i'),
          icon: CupertinoIcons.scissors,
          tooltip: 'Dub the whole video or only a part of it',
          label: clip ? 'Only a clip' : 'Whole video',
          value: clip ? 'clip' : 'whole',
          items: const {'whole': 'Whole video', 'clip': 'Only a clip'},
          onChanged: (v) {
            setState(() => v == 'clip' ? _clipOn.add(f) : _clipOn.remove(f));
            _estimateSoon();
          },
        ),
        if (clip) ...[
          SizedBox(
            width: 80,
            child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder,
              key: Key('clip-start-$i'),
              controller: _ctl(_startC, f),
              placeholder: 'start 1:45',
            ),
          ),
          SizedBox(
            width: 124,
            child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder,
              key: Key('clip-end-$i'),
              controller: _ctl(_endC, f),
              placeholder: 'end 3:45 or 120 s',
            ),
          ),
        ],
        MenuPick<String>(
          key: Key('mode-$i'),
          icon: _subs.contains(f) ? CupertinoIcons.captions_bubble : CupertinoIcons.mic,
          tooltip: 'Make an English dub, or only an English subtitle track (no GPU)',
          label: _subs.contains(f) ? 'Only English subtitles' : 'Dub',
          value: _subs.contains(f) ? 'subs' : 'dub',
          items: const {'dub': 'Dub', 'subs': 'Only English subtitles'},
          onChanged: (v) {
            setState(() => v == 'subs' ? _subs.add(f) : _subs.remove(f));
            _estimateSoon();
          },
        ),
        if (_usable(f) && est != null && !est.failed) Text(est.text, key: Key('estimate-$i'), style: grey),
        if (_usable(f) && !clip && !_subs.contains(f) && (est?.videoS ?? 0) > 3600)
          Text('Over an hour: "Only a clip" uses fewer Colab units.', key: Key('clip-hint-$i'), style: grey),
      ]),
    );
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
    final tag = s?.kodamaJob;
    if (s != null && tag != null && tag.known) return _taggedLine(t, i, f, tag);
    final blocked = s != null && !_possible(f) && !_hasEnglishAudio(f);
    final english = _hasEnglishAudio(f) && !_englishOk.contains(f);
    return Padding(
      padding: const EdgeInsets.only(left: 12, bottom: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, key: Key('source-$i'), style: t.caption1),
          if (s != null && s.audio.isNotEmpty) _audioChoices(t, i, f, s),
          if (s?.trackNote != null) Text(s!.trackNote!, key: Key('track-note-$i'), style: grey),
          if (tag != null)
            Text('Made by Kodama earlier; that job is no longer in the Library.', key: Key('tagged-$i'), style: grey),
          if (s?.note != null && !blocked) Text(s!.note!, key: Key('source-note-$i'), style: grey),
          if (english)
            Text('This video already has English audio. Dub anyway?',
                key: Key('english-audio-$i'), style: t.caption1.copyWith(color: Brand.warningText)),
          if (blocked)
            Text(
              _subs.contains(f)
                  ? 'Skipped: it already has English subtitles.'
                  : '${s.reason ?? 'It cannot be dubbed.'}${s.canSubtitle ? ' Choose "Only English subtitles" for that.' : ''}',
              key: Key('source-block-$i'),
              style: t.caption1.copyWith(color: Brand.warningText),
            ),
        ],
      ),
    );
  }

  /// M8b: "Audio: Japanese ▾" (the user corrects the language), the track menu when there are several audio
  /// tracks, and "Dub anyway" when Kodama decided the video is already English. The user's choice wins.
  Widget _audioChoices(MacosTypography t, int i, String f, SourceInfo s) {
    final lang = s.language;
    final name = lang == null ? '?' : audioLanguages[lang] ?? lang;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Wrap(spacing: 10, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center, children: [
        MenuPick<String>(
          key: Key('audio-language-$i'),
          icon: CupertinoIcons.waveform,
          tooltip: s.sure
              ? 'The language spoken in the video (change it if Kodama got it wrong)'
              : 'Kodama isn\'t fully sure. Change it here if it\'s wrong.',
          label: 'Audio: $name${s.sure ? '' : ' (probably)'}',
          maxLabel: 34,
          value: lang,
          items: {
            ...audioLanguages,
            if (lang != null && !audioLanguages.containsKey(lang)) lang: lang,
          },
          onChanged: (v) {
            setState(() {
              _lang[f] = v;
              if (v != 'en') _force.remove(f);
            });
            _estimateSoon();
            _replan(f);
          },
        ),
        if (s.audio.length > 1)
          MenuPick<int>(
            key: Key('audio-track-$i'),
            icon: CupertinoIcons.speaker_2,
            tooltip: 'The audio track to dub from (the others stay in the video)',
            label: 'Track ${s.dubbedTrack?.number ?? ''}'.trim(),
            value: s.audioTrack,
            items: {
              for (final (n, a) in s.audio.indexed)
                if (a.index != null)
                  a.index!: '${a.language == null ? '?' : audioLanguages[a.language] ?? a.language} (track ${a.number ?? n + 1})',
            },
            onChanged: (v) {
              setState(() {
                _track[f] = v;
                _lang.remove(f); // the language of the other track comes from its own speech
              });
              _estimateSoon();
              _replan(f);
            },
          ),
        if (_asksDubAnyway(f))
          AppButton(
            key: Key('dub-anyway-$i'),
            controlSize: ControlSize.small,
            secondary: true,
            onPressed: () {
              setState(() => _dubAnyway(f));
              _estimateSoon();
            },
            child: const Text('Dub anyway'),
          ),
      ]),
    );
  }

  /// M8b: a Kodama dub of a job in the Library: connected to it again; Watch & review, or "Prepare again" when
  /// its dub cache was cleared.
  Widget _taggedLine(MacosTypography t, int i, String f, TaggedDub tag) {
    final grey = t.caption1.copyWith(color: CupertinoColors.secondaryLabel.resolveFrom(context));
    final title = tag.title ?? 'a video in your Library';
    return Padding(
      padding: const EdgeInsets.only(left: 12, bottom: 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('This is Kodama\'s dub of $title${_reconnected.contains(f) || tag.isOutput ? ' — connected to it again' : ''}.',
            key: Key('tagged-$i'), style: t.caption1),
        if (!tag.cache)
          Text('Its dub files were cleared to save space, so Watch & review and Fix need it prepared again '
              '(a few minutes on this computer, no GPU).', key: Key('tagged-cache-$i'), style: grey),
        const SizedBox(height: 4),
        Wrap(spacing: 8, runSpacing: 4, children: [
          if (tag.cache)
            AppButton(
              key: Key('tagged-review-$i'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () {
                _remove(f);
                GoRouter.of(context).go('/review/${tag.id}');
              },
              child: const Text('Watch & review'),
            )
          else
            AppButton(
              key: Key('tagged-prepare-$i'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () async {
                await ref.read(queueProvider.notifier).prepareAgain(tag.id);
                if (mounted) _remove(f);
              },
              child: const Text('Prepare again'),
            ),
        ]),
      ]),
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
          if (name != null)
            AppButton(
              key: Key('series-style-$i'),
              controlSize: ControlSize.small,
              secondary: true,
              onPressed: () => showStyleSheet(context, ref, name),
              child: const Text('Translation style'),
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
              child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, key: const Key('series-new'), controller: _newSeries, placeholder: 'Series name'),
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

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/api/models.dart';
import '../../../core/platform/desktop.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../shell/engine_banner.dart';
import '../application/queue_controller.dart';
import 'job_tile.dart';

const videoExtensions = {'.mkv', '.mp4', '.mov', '.webm', '.avi', '.m4v', '.ts', '.m2ts', '.wmv', '.flv'};
const gpuChoices = {'colab': 'Colab', 'kaggle': 'Kaggle', 'manual': 'Manual'};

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
  String? _note;

  @override
  void dispose() {
    _start.dispose();
    _duration.dispose();
    super.dispose();
  }

  void _stage(Iterable<String> paths) {
    final videos = paths.where((f) => videoExtensions.contains(p.extension(f).toLowerCase())).toList();
    final skipped = paths.length - videos.length;
    setState(() {
      for (final v in videos) {
        if (!_staged.contains(v)) _staged.add(v);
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

  Future<void> _dub() async {
    final prefs = ref.read(prefsProvider);
    double? duration;
    if (_clip) {
      duration = double.tryParse(_duration.text.trim());
      if (_start.text.trim().isEmpty || duration == null || duration <= 0) {
        setState(() => _note = 'For a clip, give a start (e.g. 13:30) and a duration in seconds (e.g. 80).');
        return;
      }
    }
    setState(() => _busy = true);
    final ok = await ref.read(queueProvider.notifier).addFiles(
          List.of(_staged),
          outputDir: prefs.outputDir,
          options: JobOptions(gpu: prefs.gpu, start: _clip ? _start.text.trim() : null, duration: duration),
        );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (ok) _staged.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(queueProvider);
    final prefs = ref.watch(prefsProvider);
    final t = MacosTheme.of(context).typography;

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
          _dropZone(t),
          if (_note != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_note!, style: t.caption1)),
          if (_staged.isNotEmpty) _stagedPanel(t, prefs, q.connected),
          const SizedBox(height: 12),
          Row(children: [
            Text('Output folder: ', style: t.body),
            Expanded(
              child: Text(prefs.outputDir ?? 'next to the engine (output/)',
                  key: const Key('output-dir'), style: t.body, overflow: TextOverflow.ellipsis),
            ),
            PushButton(
              key: const Key('choose-output'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: _pickOutput,
              child: const Text('Choose…'),
            ),
          ]),
          if (q.lastError != null) _requestError(t, q.lastError!),
          const SizedBox(height: 16),
          Text('Jobs', style: t.title3),
          const SizedBox(height: 8),
          if (q.jobs.isEmpty)
            Text(q.connected ? 'No jobs yet.' : 'Waiting for the engine…', style: t.body)
          else
            for (final v in q.jobs) JobTile(v, key: ValueKey(v.job.id)),
        ],
      ),
    );
  }

  Widget _dropZone(MacosTypography t) => GestureDetector(
        onTap: _pick,
        child: Container(
          key: const Key('drop-zone'),
          height: 110,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: _dragging ? CupertinoColors.activeBlue.withValues(alpha: 0.12) : null,
            border: Border.all(
              color: _dragging ? CupertinoColors.activeBlue : CupertinoColors.systemGrey,
              width: _dragging ? 2 : 1,
            ),
          ),
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const MacosIcon(CupertinoIcons.film, size: 28),
              const SizedBox(height: 6),
              Text('Drop videos here', style: t.headline),
              const SizedBox(height: 4),
              PushButton(
                key: const Key('add-videos'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: _pick,
                child: const Text('Choose videos…'),
              ),
            ]),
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
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final f in _staged)
            Row(children: [
              Expanded(child: Text(p.basename(f), style: t.body, overflow: TextOverflow.ellipsis)),
              MacosIconButton(
                icon: const MacosIcon(CupertinoIcons.xmark_circle, size: 14),
                onPressed: () => setState(() => _staged.remove(f)),
              ),
            ]),
          const SizedBox(height: 8),
          Row(children: [
            Text('GPU: ', style: t.body),
            MacosPopupButton<String>(
              key: const Key('gpu-choice'),
              value: prefs.gpu,
              onChanged: (v) => v == null ? null : ref.read(prefsProvider.notifier).setGpu(v),
              items: [
                for (final e in gpuChoices.entries) MacosPopupMenuItem(value: e.key, child: Text(e.value)),
              ],
            ),
            const SizedBox(width: 16),
            MacosCheckbox(value: _clip, onChanged: (v) => setState(() => _clip = v)),
            const SizedBox(width: 6),
            Text('Only a clip', style: t.body),
            if (_clip) ...[
              const SizedBox(width: 8),
              SizedBox(
                width: 80,
                child: MacosTextField(key: const Key('clip-start'), controller: _start, placeholder: 'start 13:30'),
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: 70,
                child: MacosTextField(key: const Key('clip-duration'), controller: _duration, placeholder: 'sec'),
              ),
            ],
            const Spacer(),
            PushButton(
              key: const Key('dub'),
              controlSize: ControlSize.large,
              onPressed: connected && !_busy ? _dub : null,
              child: Text(_staged.length == 1 ? 'Dub' : 'Dub ${_staged.length} videos'),
            ),
          ]),
        ]),
      );

  Widget _requestError(MacosTypography t, ApiError e) => Container(
        key: const Key('request-error'),
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: CupertinoColors.systemRed.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(e.message, style: t.body.copyWith(fontWeight: FontWeight.w600)),
              if (e.action.isNotEmpty) Text('What to do: ${e.action}', style: t.body),
            ]),
          ),
          MacosIconButton(
            icon: const MacosIcon(CupertinoIcons.xmark, size: 12),
            onPressed: ref.read(queueProvider.notifier).dismissError,
          ),
        ]),
      );
}

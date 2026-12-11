import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/api/models.dart';
import '../../core/engine/engine_providers.dart';
import '../../core/ui/app_button.dart';
import '../../core/ui/brand.dart';
import '../review/application/review_controller.dart';
import '../review/data/dub_player.dart';
import 'presentation/voice_tools.dart' show episodeText, secs;

/// M7e "I don't like this voice" (from Ask Kodama and Fix → Wrong voice): 2–3 other voices of the character from
/// the series library, each with a short sample. The chosen one becomes the character's voice for the whole series
/// (kept: new episodes never pick another one); then the episode's lines of that character are offered for re-dub
/// with the estimate, added to the pending fixes (nothing runs until Apply fixes).
Future<void> showVoiceChoice(BuildContext context,
    {required String seriesId, required String character, String? jobId, List<int> lineIds = const []}) async {
  await showMacosSheet<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => MacosSheet(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: SingleChildScrollView(
          child: VoiceChoice(
            seriesId: seriesId,
            character: character,
            jobId: jobId,
            lineIds: lineIds,
            onDone: () => Navigator.of(ctx).pop(),
          ),
        ),
      ),
    ),
  );
}

class VoiceChoice extends ConsumerStatefulWidget {
  const VoiceChoice({
    super.key,
    required this.seriesId,
    required this.character,
    required this.onDone,
    this.jobId,
    this.lineIds = const [],
  });

  final String seriesId, character;
  final String? jobId;

  /// The episode's lines of this character (offered for re-dub after a new voice is chosen).
  final List<int> lineIds;
  final VoidCallback onDone;

  @override
  ConsumerState<VoiceChoice> createState() => _VoiceChoiceState();
}

class _VoiceChoiceState extends ConsumerState<VoiceChoice> {
  VoiceAlternatives? _alts;
  String? _error;
  bool _busy = false;
  String? _chosen; // the alternative just chosen: now the re-dub offer
  RedubEstimate? _estimate;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final a = await api.voiceAlternatives(widget.seriesId, widget.character);
      if (mounted) setState(() => _alts = a);
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    }
  }

  Future<void> _sample(VoiceAlternative a) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final wav = await api.voiceSample(widget.seriesId, widget.character, clips: a.clips);
      await ref.read(clipPlayerProvider).play(wav);
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    }
  }

  Future<void> _use(VoiceAlternative a) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    setState(() => _busy = true);
    try {
      await api.patchVoices(widget.seriesId, {
        'reference': {'character': widget.character, 'clips': a.clips},
      });
      RedubEstimate? est;
      if (widget.jobId != null && widget.lineIds.isNotEmpty) {
        try {
          est = await api.redubEstimate(widget.jobId!, widget.lineIds);
        } on ApiError {
          est = null; // the offer still works without it
        }
      }
      if (!mounted) return;
      setState(() {
        _chosen = a.id;
        _estimate = est;
      });
      if (widget.jobId == null || widget.lineIds.isEmpty) widget.onDone();
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _lock(bool locked) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    setState(() => _busy = true);
    try {
      await api.patchVoices(widget.seriesId, {
        'lock': {'character': widget.character, 'locked': locked},
      });
      await _load();
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _redub() {
    final id = widget.jobId;
    if (id == null) return;
    ref.read(reviewProvider(id).notifier).addFixes({for (final l in widget.lineIds) l: const LineFix(newTake: true)});
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = CupertinoColors.systemGrey;
    final a = _alts;
    final who = widget.character;
    final n = widget.lineIds.length;
    return Column(key: const Key('voice-choice'), crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      Text('Voice of $who', style: t.title2),
      const SizedBox(height: 4),
      Text('For the whole series: every new episode uses the voice you choose here.', style: t.caption1.copyWith(color: dim)),
      const SizedBox(height: 10),
      if (_error != null) ErrorLine(_error!, key: const Key('voice-choice-error')),
      if (_chosen != null) ...[
        Text('$who now has this voice for the series.', key: const Key('voice-chosen'), style: t.body),
        const SizedBox(height: 6),
        Text(
          'Re-dub $who\'s $n line${n == 1 ? '' : 's'} in this episode with it?'
          '${_estimate == null ? '' : ' ${_estimate!.summary}'}',
          key: const Key('voice-redub-text'),
          style: t.body,
        ),
        const SizedBox(height: 10),
        Wrap(spacing: 8, runSpacing: 6, children: [
          AppButton(key: const Key('voice-redub'), controlSize: ControlSize.regular, onPressed: _redub, child: Text('Add $n line${n == 1 ? '' : 's'} to Fixes')),
          AppButton(key: const Key('voice-not-now'), controlSize: ControlSize.regular, secondary: true, onPressed: widget.onDone, child: const Text('Not now')),
        ]),
        const SizedBox(height: 4),
        Text('Nothing runs until you apply the fixes.', style: t.caption1.copyWith(color: dim)),
      ] else if (a == null && _error == null)
        Text('Looking for other voices of $who…', style: t.caption1)
      else if (a != null) ...[
        Row(children: [
          Expanded(
            child: Text(
              a.locked ? 'The current voice is kept for the series.' : 'The current voice was picked automatically.',
              key: const Key('voice-lock-state'),
              style: t.body,
            ),
          ),
          AppButton(
            key: const Key('voice-lock'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: _busy ? null : () => _lock(!a.locked),
            child: Text(a.locked ? 'Choose automatically' : 'Keep this voice'),
          ),
        ]),
        const SizedBox(height: 10),
        if (a.alternatives.isEmpty)
          Text('No other clean voice of $who in this series yet. More appear after more episodes are dubbed.',
              key: const Key('voice-no-alternatives'), style: t.caption1)
        else ...[
          Text('Other voices of $who from the series:', style: t.headline),
          const SizedBox(height: 4),
          for (final x in a.alternatives)
            Container(
              key: Key('alt-${x.id}'),
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: CupertinoColors.systemGrey4),
              ),
              child: Row(children: [
                IconBtn(
                  key: Key('alt-play-${x.id}'),
                  icon: CupertinoIcons.play_fill,
                  tooltip: 'Play a short sample',
                  onPressed: () => _sample(x),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('"${x.text}"', style: t.body, maxLines: 1, overflow: TextOverflow.ellipsis),
                    Text('${episodeText(x.episode)} · ${secs(x.seconds)}', style: t.caption1.copyWith(color: dim),
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                  ]),
                ),
                const SizedBox(width: 6),
                AppButton(
                  key: Key('alt-use-${x.id}'),
                  controlSize: ControlSize.regular,
                  onPressed: _busy ? null : () => _use(x),
                  child: const Text('Use this voice'),
                ),
              ]),
            ),
        ],
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerRight,
          child: AppButton(key: const Key('voice-close'), controlSize: ControlSize.regular, secondary: true, onPressed: widget.onDone, child: const Text('Close')),
        ),
      ],
    ]);
  }
}

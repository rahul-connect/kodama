import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';

import '../../../core/ui/brand.dart';
import '../../../core/api/engine_api.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/tick_box.dart';
import '../../review/data/dub_player.dart';
import '../voice_choice.dart';

/// The saved voice of one character of a series (M6 voice library), reached only from Refine → Wrong voice:
/// ▶ Sample, Rename, Merge with another character, and which clips the voice copies (Automatic by default).
/// The library itself works on its own: filled after every dub, deleted after 6 weeks unused.
String episodeText(String e) => e.replaceAll('_', ' ');

String secs(double s) => '${s.toStringAsFixed(1)} s';

class VoiceTools extends ConsumerStatefulWidget {
  const VoiceTools({super.key, required this.seriesId, required this.character, this.jobId, this.lineIds = const []});

  final String seriesId;
  final String character;

  /// M7e: the episode being reviewed and its lines of this character (re-dub offer after choosing a new voice).
  final String? jobId;
  final List<int> lineIds;

  @override
  ConsumerState<VoiceTools> createState() => _VoiceToolsState();
}

enum _Panel { rename, merge, reference }

class _VoiceToolsState extends ConsumerState<VoiceTools> {
  SeriesVoices? _voices;
  ApiError? _error;
  String? _note;
  String? _open; // character with an open panel
  _Panel? _panel;
  final Set<String> _picked = {};
  final _rename = TextEditingController();
  String? _mergeInto;
  bool _busy = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _rename.dispose();
    super.dispose();
  }

  Future<T?> _run<T>(Future<T> Function(EngineApi api) f) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return null;
    try {
      final r = await f(api);
      if (mounted) setState(() => _error = null);
      return r;
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = e);
      return null;
    }
  }

  Future<void> _load() async {
    final v = await _run((api) => api.seriesVoices(widget.seriesId));
    if (mounted) {
      setState(() {
        _voices = v;
        _loaded = true;
      });
    }
  }

  Future<void> _patch(Map<String, Object?> change) async {
    final id = widget.seriesId;
    setState(() => _busy = true);
    final v = await _run((api) => api.patchVoices(id, change));
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (v != null) {
        _voices = v;
        _note = 'Saved. The next dub of this series uses it.';
        _open = null;
        _panel = null;
      }
    });
  }

  Future<void> _play(Future<Uint8List> Function(EngineApi api) audio) async {
    final wav = await _run(audio);
    if (wav != null) await ref.read(clipPlayerProvider).play(wav);
  }

  void _openPanel(VoiceCharacter c, _Panel p) => setState(() {
        if (_open == c.name && _panel == p) {
          _open = null;
          _panel = null;
          return;
        }
        _open = c.name;
        _panel = p;
        _rename.text = c.name;
        _picked
          ..clear()
          ..addAll(c.reference.clips);
        _mergeInto = _voices!.characters.map((x) => x.name).where((n) => n != c.name).firstOrNull;
      });

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final v = _voices;
    final k = widget.character.toLowerCase();
    final c = v?.characters
        .where((x) => x.name.toLowerCase() == k || x.aliases.any((a) => a.toLowerCase() == k))
        .firstOrNull;
    return Column(
      key: const Key('voice-tools'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_error != null) _errorBox(t, _error!),
        if (_note != null) Text(_note!, key: const Key('voices-note'), style: t.caption1),
        if (!_loaded) Text('Loading the saved voice…', style: t.caption1),
        if (_loaded && c == null && _error == null)
          Text('No saved voice of ${widget.character} yet: it is added after a dub with enough clean speech.',
              key: const Key('no-saved-voice'), style: t.caption1),
        if (c != null) _character(t, c),
      ],
    );
  }

  Widget _box({Key? key, required Widget child, bool selected = false}) => Builder(
        builder: (context) {
          return Container(
            key: key,
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: selected ? Brand.strong(context) : CupertinoColors.systemGrey4),
            ),
            child: child,
          );
        },
      );

  String _quality(VoiceReference r) => switch (r.quality) {
        'good' => 'good',
        'usable' => 'usable',
        _ => 'none',
      };

  Widget _character(MacosTypography t, VoiceCharacter c) {
    final r = c.reference;
    final open = _open == c.name ? _panel : null;
    final others = _voices!.characters.map((x) => x.name).where((n) => n != c.name).toList();
    return _box(
      key: Key('voice-${c.name}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(c.name, style: t.headline.copyWith(fontWeight: FontWeight.w600)),
          if (c.aliases.isNotEmpty) Text('Also called ${c.aliases.join(', ')}', style: t.caption1),
          Text(
            '${c.clips} clip${c.clips == 1 ? '' : 's'} from ${c.episodes} episode${c.episodes == 1 ? '' : 's'} · '
            '${secs(c.seconds)} of clean speech',
            key: Key('voice-info-${c.name}'),
            style: t.body,
          ),
          Text(
            r.quality == 'none'
                ? 'Reference: none yet'
                : 'Reference: ${secs(r.seconds)} · ${_quality(r)} · ${r.auto ? 'picked automatically' : 'picked by you'}',
            key: Key('voice-ref-${c.name}'),
            style: t.body,
          ),
          if (c.locked)
            Text('Kept for the series: new episodes always use this voice.',
                key: Key('voice-locked-${c.name}'), style: t.caption1),
          if (c.warning != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text('⚠ ${c.warning}', key: Key('voice-warn-${c.name}'), style: t.caption1),
            ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              AppButton(
                key: Key('sample-${c.name}'),
                controlSize: ControlSize.regular,
                secondary: true,
                icon: CupertinoIcons.play_fill,
                onPressed: r.quality == 'none' ? null : () => _play((api) => api.voiceSample(widget.seriesId, c.name)),
                child: const Text('Sample'),
              ),
              AppButton(
                key: Key('dislike-${c.name}'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () async {
                  await showVoiceChoice(context,
                      seriesId: widget.seriesId, character: c.name, jobId: widget.jobId, lineIds: widget.lineIds);
                  await _load();
                },
                child: const Text("I don't like this voice"),
              ),
              AppButton(
                key: Key('lock-${c.name}'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: _busy || r.quality == 'none'
                    ? null
                    : () => _patch({'lock': {'character': c.name, 'locked': !c.locked}}),
                child: Text(c.locked ? 'Choose automatically' : 'Keep this voice'),
              ),
              AppButton(
                key: Key('rename-${c.name}'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => _openPanel(c, _Panel.rename),
                child: const Text('Rename'),
              ),
              if (others.isNotEmpty)
                AppButton(
                  key: Key('merge-${c.name}'),
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: () => _openPanel(c, _Panel.merge),
                  child: const Text('Merge'),
                ),
              if (c.candidates.isNotEmpty)
                AppButton(
                  key: Key('reference-${c.name}'),
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: () => _openPanel(c, _Panel.reference),
                  child: const Text('Use a different reference'),
                ),
            ],
          ),
          if (open == _Panel.rename) _renamePanel(t, c),
          if (open == _Panel.merge) _mergePanel(t, c, others),
          if (open == _Panel.reference) _referencePanel(t, c),
        ],
      ),
    );
  }

  Widget _renamePanel(MacosTypography t, VoiceCharacter c) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(width: 220, child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, key: const Key('rename-field'), controller: _rename)),
            AppButton(
              key: const Key('rename-save'),
              controlSize: ControlSize.regular,
              onPressed: _busy
                  ? null
                  : () {
                      final to = _rename.text.trim();
                      if (to.isNotEmpty && to != c.name) _patch({'rename': {'from': c.name, 'to': to}});
                    },
              child: const Text('Rename'),
            ),
            Text('Later dubs that say "${c.name}" still use this voice.', style: t.caption1),
          ],
        ),
      );

  Widget _mergePanel(MacosTypography t, VoiceCharacter c, List<String> others) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('Same person as', style: t.body),
            MacosPopupButton<String>(
              key: const Key('merge-into'),
              value: _mergeInto,
              onChanged: (v) => setState(() => _mergeInto = v),
              items: [for (final n in others) MacosPopupMenuItem(value: n, child: Text(n))],
            ),
            AppButton(
              key: const Key('merge-go'),
              controlSize: ControlSize.regular,
              onPressed: _busy || _mergeInto == null ? null : () => _patch({'merge': {'from': c.name, 'into': _mergeInto}}),
              child: const Text('Merge'),
            ),
          ],
        ),
      );

  Widget _referencePanel(MacosTypography t, VoiceCharacter c) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('The best clean clips of ${c.name}, best first. Tick the ones the voice should copy.', style: t.caption1),
            const SizedBox(height: 4),
            for (final x in c.candidates)
              Row(
                children: [
                  IconBtn(
                    key: Key('play-${x.id}'),
                    icon: CupertinoIcons.play_fill,
                    tooltip: 'Play this clip',
                    controlSize: ControlSize.small,
                    onPressed: () => _play((api) => api.clipAudio(widget.seriesId, x.id)),
                  ),
                  Expanded(
                    child: TickBox(
                      key: Key('cand-${x.id}'),
                      value: _picked.contains(x.id),
                      onChanged: (v) => setState(() => v ? _picked.add(x.id) : _picked.remove(x.id)),
                      label: Text(
                        '"${x.text}" · ${secs(x.seconds)} · ${episodeText(x.episode)}',
                        style: t.body,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                AppButton(
                  key: const Key('ref-use'),
                  controlSize: ControlSize.regular,
                  onPressed: _busy || _picked.isEmpty
                      ? null
                      : () => _patch({'reference': {'character': c.name, 'clips': [
                            for (final x in c.candidates)
                              if (_picked.contains(x.id)) x.id
                          ]}}),
                  child: Text('Use ${_picked.length} clip${_picked.length == 1 ? '' : 's'}'),
                ),
                AppButton(
                  key: const Key('ref-auto'),
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: _busy ? null : () => _patch({'reference': {'character': c.name, 'clips': null}}),
                  child: const Text('Automatic (recommended)'),
                ),
              ],
            ),
          ],
        ),
      );

  Widget _errorBox(MacosTypography t, ApiError e) =>
      ErrorPanel(key: const Key('voices-error'), message: e.message, action: e.action);
}

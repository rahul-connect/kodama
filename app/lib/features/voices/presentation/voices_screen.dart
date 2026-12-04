import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/engine_api.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/tick_box.dart';
import '../../review/data/dub_player.dart';
import '../../shell/engine_banner.dart';

/// M6 "Voices": each series' voice library (characters, their reference, warnings) and name pronunciations.
/// Everything has a working default; nothing here needs listening.
class VoicesScreen extends StatelessWidget {
  const VoicesScreen({super.key});

  @override
  Widget build(BuildContext context) => MacosScaffold(
        toolBar: const ToolBar(title: Text('Voices'), titleWidth: 200),
        children: [ContentArea(builder: (context, scroll) => VoicesView(scrollController: scroll))],
      );
}

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
String dayText(DateTime d) {
  final l = d.toLocal();
  return '${l.day} ${_months[l.month - 1]} ${l.year}';
}

String episodeText(String e) => e.replaceAll('_', ' ');

String secs(double s) => '${s.toStringAsFixed(1)} s';

class VoicesView extends ConsumerStatefulWidget {
  const VoicesView({super.key, this.scrollController});

  final ScrollController? scrollController;

  @override
  ConsumerState<VoicesView> createState() => _VoicesViewState();
}

enum _Panel { rename, merge, reference }

class _VoicesViewState extends ConsumerState<VoicesView> {
  List<SeriesInfo>? _series;
  String? _selected;
  SeriesVoices? _voices;
  List<SeriesName> _names = const [];
  final Map<String, TextEditingController> _say = {};
  ApiError? _error;
  String? _note;
  String? _open; // character with an open panel
  _Panel? _panel;
  final Set<String> _picked = {};
  final _rename = TextEditingController();
  String? _mergeInto;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _rename.dispose();
    for (final c in _say.values) {
      c.dispose();
    }
    super.dispose();
  }

  EngineApi? get _api => ref.read(engineApiProvider);

  Future<T?> _run<T>(Future<T> Function(EngineApi api) f) async {
    final api = _api;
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
    final list = await _run((api) => api.listSeries());
    if (!mounted || list == null) return;
    final keep = list.any((s) => s.id == _selected) ? _selected : null;
    final first = keep ?? (list.where((s) => s.characters > 0).firstOrNull ?? list.firstOrNull)?.id;
    setState(() => _series = list);
    if (first != null) await _select(first);
  }

  Future<void> _select(String id) async {
    setState(() {
      _selected = id;
      _open = null;
      _panel = null;
    });
    final v = await _run((api) => api.seriesVoices(id));
    final n = await _run((api) => api.seriesNames(id));
    if (!mounted) return;
    setState(() {
      _voices = v;
      _names = n ?? const [];
      for (final c in _say.values) {
        c.dispose();
      }
      _say
        ..clear()
        ..addAll({for (final x in _names) x.name: TextEditingController(text: x.say)});
    });
  }

  Future<void> _keep(SeriesInfo s, bool keep) async {
    final r = await _run((api) => api.setSeriesKeep(s.id, keep));
    if (r != null && mounted) setState(() => _series = [for (final x in _series!) x.id == s.id ? r : x]);
  }

  Future<void> _delete(SeriesInfo s) async {
    final ok = await showMacosAlertDialog<bool>(
      context: context,
      builder: (ctx) => MacosAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
        title: Text('Delete the voices of ${s.name}?'),
        message: Text('This deletes the saved character voices (${bytesText(s.sizeBytes)}). Name pronunciations '
            'and dubbed videos stay. The next dub of this series starts collecting voices again.'),
        primaryButton: PushButton(
          key: const Key('confirm-delete'),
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
    final n = await _run((api) => api.deleteSeries(s.id));
    if (n != null && mounted) {
      setState(() => _note = 'Deleted ${bytesText(n)} of voices of ${s.name}.');
      await _load();
    }
  }

  Future<void> _patch(Map<String, Object?> change) async {
    final id = _selected;
    if (id == null) return;
    setState(() => _busy = true);
    final v = await _run((api) => api.patchVoices(id, change));
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (v != null) {
        _voices = v;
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

  Future<void> _saveNames() async {
    final id = _selected;
    if (id == null) return;
    final changes = <String, String?>{};
    for (final n in _names) {
      final v = _say[n.name]!.text.trim();
      if (v.isEmpty && n.setBy == 'you') changes[n.name] = null; // back to automatic
      if (v.isNotEmpty && v != n.say) changes[n.name] = v;
    }
    if (changes.isEmpty) return;
    final r = await _run((api) => api.setSeriesNames(id, changes));
    if (r != null && mounted) {
      setState(() {
        _names = r;
        for (final n in r) {
          _say[n.name]?.text = n.say;
        }
        _note = 'Saved. The next dub of this series says the names this way.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final connected = ref.watch(engineApiProvider) != null;
    return ListView(
      controller: widget.scrollController,
      padding: const EdgeInsets.all(20),
      children: [
        const EngineBanner(),
        Text(
          'Each series keeps its characters\' clean voice clips from every dub, so a character who says little in '
          'one episode still sounds like themselves. The voices are picked automatically.',
          style: t.body,
        ),
        if (_error != null) _errorBox(t, _error!),
        if (_note != null)
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(_note!, key: const Key('voices-note'), style: t.caption1)),
        const SizedBox(height: 12),
        if (!connected && _series == null) Text('Waiting for the engine…', style: t.body),
        if (_series != null && _series!.isEmpty)
          Text('No series yet. Dub a video and its characters\' voices are collected here.',
              key: const Key('no-series'), style: t.body),
        for (final s in _series ?? const <SeriesInfo>[]) _seriesRow(t, s),
        if (_voices != null) ...[
          const SizedBox(height: 16),
          Text('Characters of ${_voices!.series.name}', style: t.title3),
          const SizedBox(height: 6),
          if (_voices!.characters.isEmpty)
            Text('No voices saved yet: they are added after each dub of this series.', style: t.body),
          for (final c in _voices!.characters) _character(t, c),
          if (_names.isNotEmpty) _namesSection(t),
        ],
      ],
    );
  }

  Widget _box({Key? key, required Widget child, bool selected = false}) => Builder(
        builder: (context) {
          final theme = MacosTheme.of(context);
          return Container(
            key: key,
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: selected ? theme.primaryColor : CupertinoColors.systemGrey4),
            ),
            child: child,
          );
        },
      );

  Widget _seriesRow(MacosTypography t, SeriesInfo s) {
    final parts = [
      '${s.characters} character${s.characters == 1 ? '' : 's'}',
      bytesText(s.sizeBytes),
      if (s.lastUsed != null) 'last used ${dayText(s.lastUsed!)}',
    ];
    final when = s.keep
        ? 'Kept: never deleted automatically.'
        : s.expiresAt != null
            ? 'Deleted on ${dayText(s.expiresAt!)} if no episode of it is dubbed before.'
            : 'No voices saved yet.';
    return GestureDetector(
      key: Key('series-${s.id}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => _select(s.id),
      child: _box(
        selected: s.id == _selected,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(s.name, style: t.headline.copyWith(fontWeight: FontWeight.w600)),
            if (s.aliases.isNotEmpty)
              Text('Also: ${s.aliases.join(', ')}', style: t.caption1, overflow: TextOverflow.ellipsis, maxLines: 2),
            Text(parts.join(' · '), key: Key('series-info-${s.id}'), style: t.body),
            Text(when, key: Key('series-when-${s.id}'), style: t.caption1),
            const SizedBox(height: 6),
            Wrap(
              spacing: 16,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TickBox(
                  key: Key('keep-${s.id}'),
                  value: s.keep,
                  onChanged: s.sizeBytes > 0 || s.keep ? (v) => _keep(s, v) : null,
                  label: Text('Keep', style: t.body),
                ),
                PushButton(
                  key: Key('delete-${s.id}'),
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: s.sizeBytes > 0 ? () => _delete(s) : null,
                  child: const Text('Delete voices'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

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
              PushButton(
                key: Key('sample-${c.name}'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: r.quality == 'none' ? null : () => _play((api) => api.voiceSample(_selected!, c.name)),
                child: const Text('▶ Sample'),
              ),
              PushButton(
                key: Key('rename-${c.name}'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => _openPanel(c, _Panel.rename),
                child: const Text('Rename'),
              ),
              if (others.isNotEmpty)
                PushButton(
                  key: Key('merge-${c.name}'),
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: () => _openPanel(c, _Panel.merge),
                  child: const Text('Merge'),
                ),
              if (c.candidates.isNotEmpty)
                PushButton(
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
            SizedBox(width: 220, child: MacosTextField(key: const Key('rename-field'), controller: _rename)),
            PushButton(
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
            PushButton(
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
                  MacosIconButton(
                    key: Key('play-${x.id}'),
                    icon: const MacosIcon(CupertinoIcons.play_fill, size: 12),
                    onPressed: () => _play((api) => api.clipAudio(_selected!, x.id)),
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
                PushButton(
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
                PushButton(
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

  Widget _namesSection(MacosTypography t) => Column(
        key: const Key('names-section'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 16),
          Text('Name pronunciations', style: t.title3),
          Text('How the voice says each name in this series (checked automatically). Type a spelling that sounds right, '
              'e.g. Ah-oh-kee; leave it empty for the automatic one.', style: t.caption1),
          const SizedBox(height: 6),
          for (final n in _names)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  SizedBox(width: 140, child: Text(n.name, style: t.body, overflow: TextOverflow.ellipsis)),
                  SizedBox(width: 200, child: MacosTextField(key: Key('say-${n.name}'), controller: _say[n.name])),
                  const SizedBox(width: 8),
                  if (n.setBy == 'you') Text('yours', style: t.caption1),
                ],
              ),
            ),
          const SizedBox(height: 4),
          PushButton(
            key: const Key('names-save'),
            controlSize: ControlSize.regular,
            onPressed: _saveNames,
            child: const Text('Save pronunciations'),
          ),
        ],
      );

  Widget _errorBox(MacosTypography t, ApiError e) => Container(
        key: const Key('voices-error'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: CupertinoColors.systemRed.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(e.message, style: t.body.copyWith(fontWeight: FontWeight.w600)),
            if (e.action.isNotEmpty) Text('What to do: ${e.action}', style: t.body),
          ],
        ),
      );
}

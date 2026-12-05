import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:aidub_studio/core/ui/app_button.dart';

import '../../../core/ui/brand.dart';
import '../../voices/presentation/voice_tools.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/tick_box.dart';
import '../application/review_controller.dart';
import '../data/dub_player.dart';

/// The quick-fix kinds of the timeline menu, in menu order.
const quickKinds = ['wrong_voice', 'wrong_words', 'too_fast', 'cut_off', 'wrong_emotion', 'keep_original'];

/// What was picked on the lines lane: the lines it touches and the stretch (video seconds).
class LaneSelection {
  const LaneSelection(this.ids, this.from, this.to);

  final List<int> ids;
  final double from, to;
}

/// The small menu under the timeline: "Lines 3–5 · Wrong voice · Wrong words · … · ✕".
class QuickMenu extends StatelessWidget {
  const QuickMenu({super.key, required this.selection, required this.onPick, required this.onClose, this.onDescribe});

  final LaneSelection selection;
  final ValueChanged<String> onPick;
  final VoidCallback onClose;

  /// "Describe the problem…" for the picked stretch (also where no line is dubbed).
  final VoidCallback? onDescribe;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final ids = selection.ids;
    final what = ids.isEmpty
        ? 'No dubbed line here'
        : ids.length == 1
            ? 'Line ${ids.first}'
            : 'Lines ${ids.first}–${ids.last} (${ids.length})';
    return Container(
      key: const Key('quick-menu'),
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
      decoration: BoxDecoration(
        color: Brand.strong(context).withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: Wrap(spacing: 4, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            const Icon(CupertinoIcons.pencil, size: 13),
            Text('Fix', key: const Key('quick-title'), style: t.caption1.copyWith(fontWeight: FontWeight.w700)),
            Text('$what:', key: const Key('quick-what'), style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
            if (ids.isNotEmpty)
              for (final k in quickKinds)
                AppButton(
                  key: Key('quick-$k'),
                  controlSize: ControlSize.small,
                  secondary: true,
                  onPressed: () => onPick(k),
                  child: Text(fixKindText(k)),
                ),
            if (onDescribe != null)
              AppButton(
                key: const Key('quick-describe'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: onDescribe,
                child: const Text('Describe the problem…'),
              ),
          ]),
        ),
        IconBtn(
          key: const Key('quick-close'),
          icon: CupertinoIcons.xmark,
          tooltip: 'Close',
          controlSize: ControlSize.small,
          onPressed: onClose,
        ),
      ]),
    );
  }
}

/// The details of a quick fix that needs them (voice, words, shorter line, emotion), above the line list.
class QuickFixForm extends ConsumerStatefulWidget {
  const QuickFixForm({super.key, required this.jobId, required this.kind, required this.ids, required this.state, required this.onDone});

  final String jobId, kind;
  final List<int> ids;
  final ReviewState state;
  final VoidCallback onDone;

  /// Wrong words / too fast are typed per line: at most this many lines at once.
  static const maxTextLines = 6;

  @override
  ConsumerState<QuickFixForm> createState() => _QuickFixFormState();
}

class _QuickFixFormState extends ConsumerState<QuickFixForm> {
  final Map<int, TextEditingController> _text = {};
  final Set<int> _busy = {};
  final _emotion = TextEditingController();
  List<VoiceMatch>? _matches;
  int? _emotionFrom;
  String? _error;
  bool _tools = false;

  Review get _c => ref.read(reviewProvider(widget.jobId).notifier);
  List<ReviewLine> get _lines =>
      [for (final id in widget.ids) ?widget.state.lines.lines.where((l) => l.id == id).firstOrNull].map(widget.state.view).toList();

  @override
  void initState() {
    super.initState();
    final lines = _lines.take(QuickFixForm.maxTextLines);
    if (widget.kind == 'wrong_words' || widget.kind == 'too_fast') {
      for (final l in lines) {
        _text[l.id] = TextEditingController(text: l.dubText);
      }
    }
    if (widget.kind == 'too_fast') {
      for (final l in lines) {
        _adapt(l.id, 'shorter');
      }
    }
    if (widget.kind == 'wrong_voice' && widget.ids.isNotEmpty) _voices();
  }

  @override
  void dispose() {
    for (final c in _text.values) {
      c.dispose();
    }
    _emotion.dispose();
    super.dispose();
  }

  Future<void> _voices() async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final m = await api.lineVoices(widget.jobId, widget.ids.first);
      if (mounted) setState(() => _matches = m);
    } on ApiError {
      if (mounted) setState(() => _matches = const []);
    }
  }

  Future<void> _adapt(int id, String mode) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    setState(() {
      _busy.add(id);
      _error = null;
    });
    try {
      final a = await api.adaptLine(widget.jobId, id, mode);
      if (mounted) _text[id]?.text = a.dubText;
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  void _save() {
    switch (widget.kind) {
      case 'wrong_words' || 'too_fast':
        _c.quick(widget.kind, widget.ids, texts: {for (final e in _text.entries) e.key: e.value.text});
      case 'wrong_emotion':
        _c.quick('wrong_emotion', widget.ids, emotionFrom: _emotionFrom, emotion: _emotion.text);
    }
    widget.onDone();
  }

  void _voice(String c) {
    _c.quick('wrong_voice', widget.ids, character: c);
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = CupertinoColors.systemGrey;
    final lines = _lines;
    final n = widget.ids.length;
    final title = 'Fix · ${fixKindText(widget.kind)} · ${n == 1 ? 'line ${widget.ids.first}' : '$n lines'}';
    final body = <Widget>[];
    switch (widget.kind) {
      case 'wrong_voice':
        final chars = widget.state.lines.characters;
        final m = _matches;
        body.addAll([
          Text('Which character says ${n == 1 ? 'this line' : 'these lines'}? The line will use that voice.', style: t.caption1),
          const SizedBox(height: 6),
          if (m == null)
            Text('Listening for who it sounds like…', style: t.caption1.copyWith(color: dim))
          else if (m.isNotEmpty) ...[
            Text('Sounds most like', style: t.caption1.copyWith(color: dim)),
            const SizedBox(height: 3),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final v in m)
                AppButton(
                  key: Key('voice-${v.character}'),
                  controlSize: ControlSize.regular,
                  onPressed: () => _voice(v.character),
                  child: Text('${v.character}  ${(v.score * 100).round()} %'),
                ),
            ]),
            const SizedBox(height: 6),
          ],
          Text('All characters', style: t.caption1.copyWith(color: dim)),
          const SizedBox(height: 3),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final c in chars)
              AppButton(
                key: Key('char-pick-$c'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: () => _voice(c),
                child: Text(c),
              ),
          ]),
          if (widget.state.lines.seriesId != null && lines.firstOrNull?.character != null) ...[
            const SizedBox(height: 8),
            AppButton(
              key: const Key('voice-tools-open'),
              controlSize: ControlSize.small,
              secondary: true,
              onPressed: () => setState(() => _tools = !_tools),
              child: Text(_tools ? 'Hide ${lines.first.character}\'s saved voice' : '${lines.first.character}\'s saved voice'),
            ),
            if (_tools)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: VoiceTools(seriesId: widget.state.lines.seriesId!, character: lines.first.character!),
              ),
          ],
        ]);
      case 'wrong_words' || 'too_fast':
        if (n > QuickFixForm.maxTextLines) {
          body.add(Text('The first ${QuickFixForm.maxTextLines} lines; pick a shorter range for the others.',
              style: t.caption1.copyWith(color: dim)));
        }
        if (widget.kind == 'too_fast') {
          body.add(Text('A shorter line that fits the Japanese timing; change it if you like.', style: t.caption1));
        }
        for (final l in lines.take(QuickFixForm.maxTextLines)) {
          body.addAll([
            const SizedBox(height: 6),
            Text('#${l.id} ${l.character ?? ''} · ${l.subText}', style: t.caption1.copyWith(color: dim),
                maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 3),
            MacosTextField(key: Key('qtext-${l.id}'), controller: _text[l.id]!, maxLines: 3, minLines: 1,
                enabled: !_busy.contains(l.id)),
            const SizedBox(height: 3),
            Wrap(spacing: 6, children: [
              AppButton(
                key: Key('readapt-${l.id}'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: _busy.contains(l.id) ? null : () => _adapt(l.id, 'subtitle'),
                child: Text(_busy.contains(l.id) ? 'Writing…' : 'Re-adapt from subtitle'),
              ),
              if (widget.kind == 'too_fast')
                AppButton(
                  key: Key('shorter-${l.id}'),
                  controlSize: ControlSize.small,
                  secondary: true,
                  onPressed: _busy.contains(l.id) ? null : () => _adapt(l.id, 'shorter'),
                  child: const Text('Shorter again'),
                ),
            ]),
          ]);
        }
      case 'wrong_emotion':
        final ch = lines.firstOrNull?.character;
        final same = [
          for (final l in widget.state.lines.lines)
            if (l.character == ch && !widget.ids.contains(l.id) && !l.skip) l,
        ];
        body.addAll([
          Text('A new take with a stronger emotion reference (more of the original delivery).', style: t.caption1),
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text('Should sound', style: t.caption1),
            SizedBox(width: 160, child: MacosTextField(key: const Key('qemotion'), controller: _emotion, placeholder: 'e.g. excited')),
          ]),
          if (same.isNotEmpty && ch != null) ...[
            const SizedBox(height: 6),
            Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text('Emotion like', style: t.caption1),
              MacosPopupButton<int>(
                key: const Key('qemotion-from'),
                value: _emotionFrom ?? -1,
                onChanged: (v) => setState(() => _emotionFrom = v == null || v < 0 ? null : v),
                items: [
                  const MacosPopupMenuItem(value: -1, child: Text('its own clip')),
                  for (final l in same.take(30))
                    MacosPopupMenuItem(value: l.id, child: Text(_short('#${l.id} ${l.dubText}'))),
                ],
              ),
            ]),
          ],
        ]);
    }
    final needsSave = widget.kind != 'wrong_voice';
    return Container(
      key: const Key('quick-form'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Brand.strong(context).withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Brand.strong(context).withValues(alpha: 0.2)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: t.headline),
        const SizedBox(height: 4),
        ...body,
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: ErrorLine(_error!),
          ),
        const SizedBox(height: 8),
        Wrap(spacing: 8, children: [
          if (needsSave)
            AppButton(
              key: const Key('quick-save'),
              controlSize: ControlSize.regular,
              onPressed: _busy.isNotEmpty ? null : _save,
              child: const Text('Add fix'),
            ),
          AppButton(
            key: const Key('quick-cancel'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: widget.onDone,
            child: const Text('Cancel'),
          ),
        ]),
      ]),
    );
  }
}

String _short(String s) => s.length <= 32 ? s : '${s.substring(0, 31)}…';

/// "Describe the problem": the LLM turns the user's words into proposed fixes, shown for confirmation.
class DescribeBox extends ConsumerStatefulWidget {
  const DescribeBox({super.key, required this.jobId, required this.state, required this.atS, required this.onClose,
      this.initial = ''});

  final String jobId;
  final ReviewState state;

  /// What the box starts with, e.g. "From 0:13 to 0:16 (lines 3–5): ".
  final String initial;

  /// The player position (video seconds), sent along so "here" and "now" make sense.
  final double? Function() atS;
  final VoidCallback onClose;

  @override
  ConsumerState<DescribeBox> createState() => _DescribeBoxState();
}

class _DescribeBoxState extends ConsumerState<DescribeBox> {
  late final _text = TextEditingController(text: widget.initial)
    ..selection = TextSelection.collapsed(offset: widget.initial.length);
  bool _busy = false;
  Described? _got;
  String? _error;
  final Set<int> _offFix = {};
  final Set<String> _offName = {};

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _ask() async {
    final api = ref.read(engineApiProvider);
    final q = _text.text.trim();
    if (api == null || q.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
      _got = null;
    });
    try {
      final d = await api.describe(widget.jobId, q, atS: widget.atS());
      if (mounted) {
        setState(() {
          _got = d;
          _offFix.clear();
          _offName.clear();
        });
      }
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _add() {
    final d = _got;
    if (d == null) return;
    final c = ref.read(reviewProvider(widget.jobId).notifier);
    final fixes = <int, LineFix>{};
    for (final (i, f) in d.fixes.indexed) {
      if (_offFix.contains(i)) continue;
      fixes[f.line] = (fixes[f.line] ?? const LineFix()).merge(LineFix.fromChange(f.change));
    }
    c.addFixes(fixes, names: {for (final n in d.names) if (!_offName.contains(n.name)) n.name: n.say});
    setState(() {
      _got = null;
      _text.clear();
    });
    widget.onClose();
  }

  String _change(ProposedFix f) {
    final c = f.change;
    final l = widget.state.lines.lines.where((x) => x.id == f.line).firstOrNull;
    final parts = <String>[
      if (c['character'] != null) 'voice of ${c['character']}',
      if (c['dub_text'] != null) '"${c['dub_text']}"',
      if (c['skip'] == true) 'keep the original voice',
      if (c['new_take'] == true) 'new take',
      if (c['stronger_emotion'] == true) 'stronger emotion',
      if (c['emotion'] != null) 'sounding ${c['emotion']}',
      if (c['more_room'] == true) 'more room',
    ];
    return '#${f.line}${l?.character != null ? ' ${l!.character}' : ''} · ${fixKindText(f.kind)}: ${parts.join(', ')}';
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = CupertinoColors.systemGrey;
    final d = _got;
    final chosen = d == null ? 0 : d.fixes.length - _offFix.length + d.names.length - _offName.length;
    return Container(
      key: const Key('describe-box'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: CupertinoColors.systemPurple.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: CupertinoColors.systemPurple.withValues(alpha: 0.3)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Describe the problem', style: t.headline),
        const SizedBox(height: 4),
        MacosTextField(
          key: const Key('describe'),
          controller: _text,
          maxLines: 3,
          minLines: 1,
          placeholder: 'e.g. Ippo sounds bored at 12:40, and Sendo\'s name is wrong',
          onSubmitted: (_) => _ask(),
        ),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          AppButton(
            key: const Key('describe-go'),
            controlSize: ControlSize.regular,
            onPressed: _busy ? null : _ask,
            child: Text(_busy ? 'Thinking…' : 'Suggest fixes'),
          ),
          AppButton(
            key: const Key('describe-close'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: widget.onClose,
            child: const Text('Close'),
          ),
          Text('Nothing changes until you add the fixes you want.', style: t.caption1.copyWith(color: dim)),
        ]),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: ErrorLine(_error!, key: const Key('describe-error')),
          ),
        if (d != null) ...[
          const SizedBox(height: 8),
          if (d.fixes.isEmpty && d.names.isEmpty) Text('No fixes found.', style: t.body),
          for (final (i, f) in d.fixes.indexed)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: TickBox(
                key: Key('proposal-$i'),
                value: !_offFix.contains(i),
                onChanged: (v) => setState(() => v ? _offFix.remove(i) : _offFix.add(i)),
                label: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(_change(f), style: t.body),
                  if (f.why.isNotEmpty) Text(f.why, style: t.caption1.copyWith(color: dim)),
                ]),
              ),
            ),
          for (final n in d.names)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: TickBox(
                key: Key('proposal-name-${n.name}'),
                value: !_offName.contains(n.name),
                onChanged: (v) => setState(() => v ? _offName.remove(n.name) : _offName.add(n.name)),
                label: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Say "${n.name}" as "${n.say}" (whole series)', style: t.body),
                  if (n.why.isNotEmpty) Text(n.why, style: t.caption1.copyWith(color: dim)),
                ]),
              ),
            ),
          if (d.note.isNotEmpty) Text(d.note, key: const Key('describe-note'), style: t.caption1.copyWith(color: dim)),
          if (d.fixes.isNotEmpty || d.names.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(spacing: 8, children: [
              AppButton(
                key: const Key('describe-add'),
                controlSize: ControlSize.regular,
                onPressed: chosen == 0 ? null : _add,
                child: Text('Add $chosen fix${chosen == 1 ? '' : 'es'}'),
              ),
              AppButton(
                key: const Key('describe-dismiss'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => setState(() => _got = null),
                child: const Text('Dismiss'),
              ),
            ]),
          ],
        ],
      ]),
    );
  }
}

/// Earlier versions of a line: listen, or make one the pending fix again.
class LineVersions extends ConsumerStatefulWidget {
  const LineVersions({super.key, required this.jobId, required this.line});

  final String jobId;
  final ReviewLine line;

  @override
  ConsumerState<LineVersions> createState() => _LineVersionsState();
}

class _LineVersionsState extends ConsumerState<LineVersions> {
  List<LineVersion>? _v;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final v = await api.lineVersions(widget.jobId, widget.line.id);
      if (mounted) setState(() => _v = v);
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    }
  }

  Future<void> _play(LineVersion v) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final wav = await api.versionAudio(widget.jobId, widget.line.id, v.version);
      await ref.read(clipPlayerProvider).play(wav);
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = '${e.message} ${e.action}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final id = widget.line.id;
    final v = _v;
    return Padding(
      key: Key('versions-list-$id'),
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (v == null && _error == null) Text('Loading…', style: t.caption1),
        if (_error != null) ErrorLine(_error!),
        for (final x in (v ?? const <LineVersion>[]).reversed)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Wrap(spacing: 6, runSpacing: 3, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text(
                'Before (v${x.version}): ${x.skip ? 'original voice' : '"${x.dubText}"'}'
                '${x.character != null && x.character != widget.line.character ? ' · ${x.character}' : ''}'
                '${x.take != null ? ' · ${x.take!.text}' : ''}',
                style: t.caption1,
              ),
              if (x.audio)
                IconBtn(
                  key: Key('vplay-$id-${x.version}'),
                  icon: CupertinoIcons.play_fill,
                  tooltip: 'Play this version',
                  controlSize: ControlSize.small,
                  onPressed: () => _play(x),
                ),
              AppButton(
                key: Key('revert-$id-${x.version}'),
                controlSize: ControlSize.mini,
                secondary: true,
                onPressed: () => ref.read(reviewProvider(widget.jobId).notifier).revert(id, x.version),
                child: const Text('Revert to this'),
              ),
            ]),
          ),
      ]),
    );
  }
}

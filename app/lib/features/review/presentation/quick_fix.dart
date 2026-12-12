import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:kodama/core/ui/app_button.dart';

import '../../../core/ui/brand.dart';
import '../../voices/presentation/voice_tools.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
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

/// The details of a quick fix that needs them (voice, words, shorter line, emotion), above the line list.
class QuickFixForm extends ConsumerStatefulWidget {
  const QuickFixForm(
      {super.key, required this.jobId, required this.kind, required this.ids, required this.state, required this.onDone,
      this.onNote});

  /// A short confirmation for the window ("Added to Fixes"), after the form closed.
  final ValueChanged<String>? onNote;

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

  /// Wrong voice: "New character…" / "Rename character" open a name field.
  String? _naming; // 'new' | 'rename'
  final _name = TextEditingController();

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
    _name.dispose();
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

  /// v1.0.8: the line is re-dubbed in [c]'s voice ("Re-dub in Aoki's voice"); the panel closes and says so.
  void _voice(String c) {
    _c.quick('wrong_voice', widget.ids, character: c);
    widget.onDone();
    widget.onNote?.call('Added to Fixes');
  }

  Future<void> _named() async {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    if (_naming == 'new') {
      // the line moves to the new character; the re-dub gives them a voice from their own lines and adds them to the
      // series' voices
      _voice(name);
      return;
    }
    final from = _lines.firstOrNull?.character;
    if (from == null) return;
    final e = await _c.renameCharacter(from, name);
    if (!mounted) return;
    if (e != null) {
      setState(() => _error = '${e.message} ${e.action}');
    } else {
      widget.onDone();
    }
  }

  Widget _nameField(MacosTypography t) {
    final rename = _naming == 'rename';
    final from = _lines.firstOrNull?.character;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
            rename
                ? 'A new name for $from in every episode of this series. The voice stays the same.'
                : 'The line moves to this character. The re-dub gives them a voice from their own lines, and they '
                    'join the series.',
            style: t.caption1),
        const SizedBox(height: 4),
        Row(children: [
          Expanded(
            child: MacosTextField(
              key: const Key('char-name'),
              controller: _name,
              decoration: Brand.field,
              placeholderStyle: Brand.placeholder,
              placeholder: rename ? 'e.g. Opponent\'s coach' : 'Character name',
              onSubmitted: (_) => _named(),
            ),
          ),
          const SizedBox(width: 6),
          AppButton(
            key: const Key('char-name-ok'),
            controlSize: ControlSize.small,
            onPressed: _named,
            child: Text(rename ? 'Rename' : 'Use'),
          ),
        ]),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = Brand.grey;
    final lines = _lines;
    final n = widget.ids.length;
    final title = 'Fix · ${fixKindText(widget.kind)} · ${n == 1 ? 'line ${widget.ids.first}' : '$n lines'}';
    final body = <Widget>[];
    switch (widget.kind) {
      case 'wrong_voice':
        final chars = widget.state.lines.characters;
        final m = _matches;
        body.addAll([
          Text('Which character says ${n == 1 ? 'this line' : 'these lines'}? '
              '${n == 1 ? 'It is' : 'They are'} re-dubbed in that character\'s voice.', style: t.caption1),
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
                  secondary: true, // outline, like the other choices: the % says how close it is
                  onPressed: () => _voice(v.character),
                  child: Text('${v.character} · ${(v.score * 100).round()} %'),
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
            AppButton(
              key: const Key('char-new'),
              controlSize: ControlSize.small,
              secondary: true,
              icon: CupertinoIcons.plus,
              onPressed: () => setState(() {
                _naming = _naming == 'new' ? null : 'new';
                _name.clear();
              }),
              child: const Text('New character…'),
            ),
            if (widget.state.lines.seriesId != null && lines.firstOrNull?.character != null)
              AppButton(
                key: const Key('char-rename'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: () => setState(() {
                  _naming = _naming == 'rename' ? null : 'rename';
                  _name.text = _naming == 'rename' ? lines.first.character! : '';
                }),
                child: Text('Rename ${lines.first.character}…'),
              ),
          ]),
          if (_naming != null) _nameField(t),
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
                child: VoiceTools(
                  seriesId: widget.state.lines.seriesId!,
                  character: lines.first.character!,
                  jobId: widget.jobId,
                  lineIds: [
                    for (final l in widget.state.lines.lines)
                      if (l.character == lines.first.character && !l.skip) l.id
                  ],
                ),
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
            MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, key: Key('qtext-${l.id}'), controller: _text[l.id]!, maxLines: 3, minLines: 1,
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
            SizedBox(width: 160, child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, key: const Key('qemotion'), controller: _emotion, placeholder: 'e.g. excited')),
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

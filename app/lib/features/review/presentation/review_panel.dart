import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/ui/tick_box.dart';
import '../../settings/presentation/provider_widgets.dart' show Badge;
import '../application/review_controller.dart';
import 'quick_fix.dart';

/// Every line with time, character, original subtitle, dub text and flags. Click a line to jump there;
/// play its original or its dub alone; "Fix…" opens the editor (text, character, keep original, names).
class ReviewPanel extends ConsumerStatefulWidget {
  const ReviewPanel({
    super.key,
    required this.jobId,
    required this.state,
    required this.current,
    required this.onJump,
    required this.onPlayLine,
    required this.busy,
    this.quickForm,
    this.atS,
  });

  /// The details of a timeline quick fix, shown above the lines while open.
  final Widget? quickForm;

  /// The player position (video seconds) for "Describe the problem".
  final double? Function()? atS;

  final String jobId;
  final ReviewState state;

  /// The line playing now (highlighted), if any.
  final int? current;
  final ValueChanged<ReviewLine> onJump;
  final void Function(ReviewLine line, {required bool original}) onPlayLine;

  /// A re-dub is running: fixes can still be collected, not applied.
  final bool busy;

  @override
  ConsumerState<ReviewPanel> createState() => _ReviewPanelState();
}

class _ReviewPanelState extends ConsumerState<ReviewPanel> {
  int? _editing;
  bool _describe = false;
  final Set<int> _versions = {};
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final s = widget.state;
    final c = ref.read(reviewProvider(widget.jobId).notifier);
    final shown = s.shown;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Wrap(spacing: 12, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Text('${s.lines.lines.length} lines', style: t.headline),
        TickBox(
          key: const Key('only-flagged'),
          value: s.onlyFlagged,
          onChanged: c.setOnlyFlagged,
          label: Text('Only flagged lines (${s.flaggedCount})', style: t.body),
        ),
        if (s.hintCount > 0)
          TickBox(
            key: const Key('show-hints'),
            value: s.showHints,
            onChanged: c.setShowHints,
            label: Text('Show minor hints', style: t.body),
          ),
        if (!s.lines.evaluated)
          Text('Not checked yet: flags come from the check after dubbing.', style: t.caption1),
        if (s.lines.dubbed && !_describe)
          PushButton(
            key: const Key('describe-open'),
            controlSize: ControlSize.small,
            secondary: true,
            onPressed: () => setState(() => _describe = true),
            child: const Text('Describe a problem…'),
          ),
      ]),
      const SizedBox(height: 8),
      if (widget.quickForm != null || _describe)
        LayoutBuilder(builder: (context, c) {
          // never more than about half of the panel: the lines stay visible
          final max = (MediaQuery.sizeOf(context).height * 0.4).clamp(160.0, 420.0);
          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: max),
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                ?widget.quickForm,
                if (_describe)
                  DescribeBox(
                    jobId: widget.jobId,
                    state: s,
                    atS: widget.atS ?? () => null,
                    onClose: () => setState(() => _describe = false),
                  ),
              ]),
            ),
          );
        }),
      Expanded(
        child: shown.isEmpty
            ? Center(child: Text(s.onlyFlagged ? 'No flagged lines. 🎉' : 'No lines.', style: t.body))
            : ListView.builder(
                key: const Key('lines'),
                controller: _scroll,
                itemCount: shown.length,
                itemBuilder: (context, i) {
                  final l = shown[i];
                  return _LineTile(
                    key: Key('line-${l.id}'),
                    line: s.view(l),
                    original: l,
                    state: s,
                    current: widget.current == l.id,
                    editing: _editing == l.id,
                    afterDubEnd: s.media?.partial == true &&
                        s.media?.dubEndS != null &&
                        l.start + s.media!.lineOffsetS >= s.media!.dubEndS!,
                    onTap: () => widget.onJump(l),
                    onPlay: (original) => widget.onPlayLine(l, original: original),
                    onEdit: () => setState(() => _editing = _editing == l.id ? null : l.id),
                    onDone: () => setState(() => _editing = null),
                    controller: c,
                    versionsOpen: _versions.contains(l.id),
                    onVersions: () => setState(() => _versions.contains(l.id) ? _versions.remove(l.id) : _versions.add(l.id)),
                    jobId: widget.jobId,
                  );
                },
              ),
      ),
      _ApplyBar(state: s, busy: widget.busy, controller: c),
    ]);
  }
}

class _LineTile extends StatelessWidget {
  const _LineTile({
    super.key,
    required this.line,
    required this.original,
    required this.state,
    required this.current,
    required this.editing,
    required this.afterDubEnd,
    required this.onTap,
    required this.onPlay,
    required this.onEdit,
    required this.onDone,
    required this.controller,
    required this.versionsOpen,
    required this.onVersions,
    required this.jobId,
  });

  final ReviewLine line, original;
  final ReviewState state;
  final bool current, editing, afterDubEnd, versionsOpen;
  final VoidCallback onTap, onEdit, onDone, onVersions;
  final String jobId;
  final ValueChanged<bool> onPlay;
  final Review controller;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final t = theme.typography;
    final l = line;
    final dim = CupertinoColors.systemGrey;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        color: current
            ? theme.primaryColor.withValues(alpha: 0.12)
            : (theme.brightness.isDark ? const Color(0xFF2A2A2C) : const Color(0xFFF5F5F7)),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: current ? theme.primaryColor : theme.dividerColor),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            key: Key('jump-${l.id}'),
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text(clock(l.start), style: t.caption1.copyWith(color: dim, fontFeatures: const [FontFeature.tabularFigures()])),
                  Text(l.character ?? 'Unknown', key: Key('char-${l.id}'), style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
                  if (l.skip) const Badge('Original voice', CupertinoColors.systemGrey),
                  if (l.pending) Badge('Fix waiting', CupertinoColors.activeBlue, key: Key('pending-${l.id}')),
                  if (afterDubEnd) const Badge('Not dubbed yet', CupertinoColors.systemOrange),
                  for (final f in _distinct(l.flags))
                    Badge(flagText(f), CupertinoColors.systemOrange, key: Key('flag-${l.id}-$f')),
                  if (state.showHints)
                    for (final f in _distinct(l.hints, skip: l.flags))
                      Badge(flagText(f), CupertinoColors.systemGrey, key: Key('hint-${l.id}-$f')),
                ]),
                const SizedBox(height: 4),
                Text(l.subText, style: t.caption1.copyWith(color: dim)),
                const SizedBox(height: 2),
                Text(l.skip ? '(the original voice is kept)' : l.dubText, key: Key('dub-${l.id}'), style: t.body),
                if (l.pending && (l.take != null || l.emotion != original.emotion))
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      'Fix: ${[
                        if (l.emotion != original.emotion && l.emotion != null) 'sound ${l.emotion}',
                        if (l.take != null) l.take!.text,
                      ].join(', ')}',
                      key: Key('take-${l.id}'),
                      style: t.caption1.copyWith(color: CupertinoColors.activeBlue),
                    ),
                  ),
                if (l.heard != null && (l.flags.contains('wrong_words') || l.hints.contains('wrong_words')))
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text('Heard: "${l.heard}"', style: t.caption1.copyWith(color: dim, fontStyle: FontStyle.italic)),
                  ),
              ]),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 0, 10, 6),
          child: Wrap(spacing: 4, runSpacing: 4, children: [
            _small('▶ Original', () => onPlay(true), Key('play-orig-${l.id}')),
            if (!original.skip) _small('▶ Dub', () => onPlay(false), Key('play-dub-${l.id}')),
            _small(editing ? 'Close' : 'Fix…', onEdit, Key('fix-${l.id}')),
            if (l.versions > 0)
              _small(versionsOpen ? 'Hide earlier' : 'Earlier (${l.versions})', onVersions, Key('versions-${l.id}')),
          ]),
        ),
        if (versionsOpen) LineVersions(jobId: jobId, line: l),
        if (editing) _Editor(key: Key('editor-${l.id}'), line: l, original: original, state: state, controller: controller, onDone: onDone),
      ]),
    );
  }

  /// One badge per wording (two checks can say the same thing in plain words).
  static List<String> _distinct(List<String> flags, {List<String> skip = const []}) {
    final seen = {for (final f in skip) flagText(f)};
    return [for (final f in flags) if (seen.add(flagText(f))) f];
  }

  static Widget _small(String label, VoidCallback onPressed, Key key) => PushButton(
        key: key,
        controlSize: ControlSize.small,
        secondary: true,
        onPressed: onPressed,
        child: Text(label),
      );
}

/// Text, character, keep original, how to say the names in this line.
class _Editor extends StatefulWidget {
  const _Editor({super.key, required this.line, required this.original, required this.state, required this.controller, required this.onDone});

  final ReviewLine line, original;
  final ReviewState state;
  final Review controller;
  final VoidCallback onDone;

  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  late final _text = TextEditingController(text: widget.line.dubText);
  late String? _character = widget.line.character;
  late bool _skip = widget.line.skip;
  late final Map<String, TextEditingController> _say = {
    for (final n in _names) n.name: TextEditingController(text: widget.state.nameFixes[n.name] ?? n.say),
  };

  List<NameInfo> get _names => widget.state.names.where((n) => n.lines.contains(widget.line.id)).toList();

  @override
  void dispose() {
    _text.dispose();
    for (final c in _say.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _save() {
    final id = widget.line.id;
    widget.controller.fix(id, dubText: _text.text, character: _character, skip: _skip);
    for (final n in _names) {
      final v = _say[n.name]!.text.trim();
      if (v.isNotEmpty && v != n.say) widget.controller.setName(n.name, v);
    }
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final chars = {...widget.state.lines.characters, ?widget.original.character}.toList();
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('What the dub says', style: t.caption1),
        const SizedBox(height: 3),
        MacosTextField(key: const Key('edit-text'), controller: _text, maxLines: 3, minLines: 1, enabled: !_skip),
        const SizedBox(height: 8),
        Wrap(spacing: 10, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          Text('Voice of', style: t.caption1),
          MacosPopupButton<String>(
            key: const Key('edit-character'),
            value: _character,
            onChanged: (v) => setState(() => _character = v),
            items: [for (final c in chars) MacosPopupMenuItem(value: c, child: Text(c.length > 24 ? '${c.substring(0, 23)}…' : c))],
          ),
          TickBox(
            key: const Key('edit-keep'),
            value: _skip,
            onChanged: (v) => setState(() => _skip = v),
            label: Text('Keep the original voice', style: t.body),
          ),
        ]),
        for (final n in _names) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text('Say "${n.name}" as', style: t.caption1),
            SizedBox(
              width: 150,
              child: MacosTextField(key: Key('edit-say-${n.name}'), controller: _say[n.name]!, placeholder: n.name),
            ),
            Text(n.setByYou ? 'set by you, whole series' : 'for the whole series', style: t.caption1),
            if (n.setByYou || widget.state.nameFixes[n.name] != null)
              PushButton(
                key: Key('edit-say-auto-${n.name}'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: () {
                  widget.controller.setName(n.name, null);
                  _say[n.name]!.text = n.name;
                },
                child: const Text('Automatic'),
              ),
          ]),
        ],
        const SizedBox(height: 10),
        Wrap(spacing: 8, children: [
          PushButton(key: const Key('edit-save'), controlSize: ControlSize.regular, onPressed: _save, child: const Text('Add fix')),
          if (widget.state.fixes.containsKey(widget.line.id))
            PushButton(
              key: const Key('edit-undo'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () {
                final o = widget.original;
                widget.controller.fix(o.id, dubText: o.dubText, character: o.character, skip: o.skip);
                widget.onDone();
              },
              child: const Text('Undo fix'),
            ),
          PushButton(controlSize: ControlSize.regular, secondary: true, onPressed: widget.onDone, child: const Text('Cancel')),
        ]),
      ]),
    );
  }
}

/// "3 fixes waiting · About 9 min …   Discard   Apply fixes".
class _ApplyBar extends StatelessWidget {
  const _ApplyBar({required this.state, required this.busy, required this.controller});

  final ReviewState state;
  final bool busy;
  final Review controller;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final n = state.pendingCount;
    final err = state.error;
    if (n == 0 && err == null && state.undo.isEmpty) return const SizedBox.shrink();
    return Container(
      key: const Key('apply-bar'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: CupertinoColors.activeBlue.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: CupertinoColors.activeBlue.withValues(alpha: 0.35)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (n > 0) ...[
          Text('$n fix${n == 1 ? '' : 'es'} waiting · ${state.redubIds.length} line${state.redubIds.length == 1 ? '' : 's'} to re-dub',
              key: const Key('pending-count'), style: t.headline),
          const SizedBox(height: 2),
          Text(
            busy
                ? 'A re-dub is running; apply these when it has finished.'
                : state.estimate?.summary ?? 'Working out how long it takes…',
            key: const Key('estimate'),
            style: t.caption1,
          ),
        ],
        if (err != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('${err.message} ${err.action}', key: const Key('apply-error'),
                style: t.caption1.copyWith(color: CupertinoColors.systemRed)),
          ),
        if (n == 0 && state.undo.isNotEmpty) Text('No fixes waiting.', style: t.caption1),
        if (n > 0 || state.undo.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 6, children: [
            if (n > 0)
            PushButton(
              key: const Key('apply'),
              controlSize: ControlSize.regular,
              onPressed: busy || state.applying ? null : controller.apply,
              child: Text(state.applying ? 'Starting…' : 'Apply fixes'),
            ),
            if (state.undo.isNotEmpty)
              PushButton(
                key: const Key('undo'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: state.applying ? null : controller.undo,
                child: const Text('Undo'),
              ),
            if (state.fixes.isNotEmpty || state.nameFixes.isNotEmpty)
              PushButton(
                key: const Key('discard'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: state.applying ? null : controller.discard,
                child: const Text('Discard'),
              ),
          ]),
        ],
      ]),
    );
  }
}

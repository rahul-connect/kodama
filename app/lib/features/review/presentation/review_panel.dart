import '../../../core/ui/brand.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:aidub_studio/core/ui/app_button.dart';

import '../../../core/api/models.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/tick_box.dart';
import '../../settings/presentation/provider_widgets.dart' show Badge;
import '../application/review_controller.dart';
import 'quick_fix.dart';

/// Every line with time, character, original subtitle, dub text and flags. Click a line to jump there;
/// play its original or its dub alone; "Refine" opens a menu: what the AI noticed (if anything) at the top,
/// the quick fixes (the matching one preselected), the editor for text, character, keep original and names, and
/// "Describe the problem". The line list shows no AI flags unless Settings → "Show AI quality hints in the list".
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
    this.describe,
    this.onDescribe,
    this.onDescribeClose,
    this.onQuick,
  });

  /// "Describe the problem" is open with this text to start from (null: closed).
  final String? describe;
  final ValueChanged<String>? onDescribe;
  final VoidCallback? onDescribeClose;

  /// A quick fix picked for one line (from its Fix… menu or one of its flags).
  final void Function(ReviewLine line, String kind)? onQuick;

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
  int? _fixMenu;
  String? _preselect;
  final Set<int> _versions = {};
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// A choice in a line's Fix… menu: a quick fix, 'edit' (the editor) or 'describe'.
  void _choose(ReviewLine l, String choice) {
    setState(() {
      _fixMenu = null;
      _preselect = null;
      _editing = choice == 'edit' ? l.id : null;
    });
    if (choice == 'describe') {
      final off = widget.state.media?.lineOffsetS ?? 0;
      widget.onDescribe?.call(describePrefill(l.start + off, l.end + off, [l.id]));
    } else if (choice != 'edit') {
      widget.onQuick?.call(l, choice);
    }
  }

  /// The AI-hint marker was clicked: the line's Fix menu opens (with what the AI noticed and its fix preselected).
  void _openFix(ReviewLine l) => setState(() {
        _fixMenu = l.id;
        _preselect = null;
        _editing = null;
      });

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final s = widget.state;
    final c = ref.read(reviewProvider(widget.jobId).notifier);
    final shown = s.shown;
    final showAiHints = ref.watch(prefsProvider.select((p) => p.showAiHints));
    // the warning and an open form never take the whole panel: each scrolls inside its share, the lines stay visible
    return LayoutBuilder(builder: (context, box) {
      final h = box.maxHeight.isFinite ? box.maxHeight : MediaQuery.sizeOf(context).height;
      return _build(context, t, s, c, shown, h, showAiHints);
    });
  }

  Widget _build(BuildContext context, MacosTypography t, ReviewState s, Review c, List<ReviewLine> shown, double h,
      bool showAiHints) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Wrap(spacing: 12, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Text('${s.lines.lines.length} lines', style: t.headline),
        // a quiet, optional filter (off by default): what the AI noticed is otherwise only shown in a line's Fix menu
        if (s.flaggedCount > 0 || s.onlyFlagged)
          TickBox(
            key: const Key('only-flagged'),
            value: s.onlyFlagged,
            onChanged: c.setOnlyFlagged,
            label: Text('Lines the AI suggests checking (${s.flaggedCount})', style: t.caption1),
          ),
        if (s.lines.dubbed && widget.describe == null)
          AppButton(
            key: const Key('describe-open'),
            controlSize: ControlSize.small,
            secondary: true,
            onPressed: () => widget.onDescribe?.call(''),
            child: const Text('Describe a problem'),
          ),
      ]),
      ConstrainedBox(
        constraints: BoxConstraints(maxHeight: (h * 0.18).clamp(44.0, 140.0)),
        child: SingleChildScrollView(child: SpeakerNotice(info: s.lines)),
      ),
      const SizedBox(height: 8),
      if (widget.quickForm != null || widget.describe != null)
        Builder(builder: (context) {
          final max = (h * 0.42).clamp(90.0, 420.0);
          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: max),
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                ?widget.quickForm,
                if (widget.describe != null)
                  DescribeBox(
                    key: ValueKey('describe-${widget.describe}'),
                    jobId: widget.jobId,
                    state: s,
                    initial: widget.describe!,
                    atS: widget.atS ?? () => null,
                    onClose: widget.onDescribeClose ?? () {},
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
                    onEdit: () => setState(() {
                      _fixMenu = _fixMenu == l.id || _editing == l.id ? null : l.id;
                      _editing = null;
                      _preselect = null;
                    }),
                    onDone: () => setState(() => _editing = null),
                    fixMenu: _fixMenu == l.id,
                    preselect: _fixMenu == l.id ? _preselect : null,
                    onFixMenu: (choice) => _choose(l, choice),
                    onMarker: () => _openFix(l),
                    aiHints: showAiHints,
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
    required this.fixMenu,
    required this.preselect,
    required this.onFixMenu,
    required this.onMarker,
    required this.aiHints,
  });

  final bool fixMenu, aiHints;
  final String? preselect;
  final ValueChanged<String> onFixMenu;
  final VoidCallback onMarker;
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
            ? Brand.strong(context).withValues(alpha: 0.07)
            : Brand.card(context),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: current ? Brand.strong(context).withValues(alpha: 0.5) : theme.dividerColor),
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
                  if (l.pending) Badge('Fix waiting', CupertinoColors.systemGrey, key: Key('pending-${l.id}')),
                  if (afterDubEnd) const Badge('Not dubbed yet', CupertinoColors.systemOrange),
                  if (aiHints && l.flagged) _AiMarker(key: Key('aihint-${l.id}'), onTap: onMarker),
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
                      style: t.caption1.copyWith(fontWeight: FontWeight.w600),
                    ),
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
            _small(editing || fixMenu ? 'Close' : 'Refine', onEdit, Key('fix-${l.id}')),
            if (l.versions > 0)
              _small(versionsOpen ? 'Hide earlier' : 'Earlier (${l.versions})', onVersions, Key('versions-${l.id}')),
          ]),
        ),
        if (fixMenu) _FixMenu(line: l, original: original, preselect: preselect, onPick: onFixMenu),
        if (versionsOpen) LineVersions(jobId: jobId, line: l),
        if (editing) _Editor(key: Key('editor-${l.id}'), line: l, original: original, state: state, controller: controller, onDone: onDone),
      ]),
    );
  }

  static Widget _small(String label, VoidCallback onPressed, Key key) => AppButton(
        key: key,
        controlSize: ControlSize.small,
        secondary: true,
        onPressed: onPressed,
        child: Text(label),
      );
}

/// "Fix…" of one line: the quick fixes, the editor, "Describe the problem…".
class _FixMenu extends StatelessWidget {
  const _FixMenu({required this.line, required this.original, required this.preselect, required this.onPick});

  final ReviewLine line, original;
  final String? preselect;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final notes = aiNotes(original);
    final chosen = preselect ?? aiFix(original);
    Widget b(String key, String label) => AppButton(
          key: Key('fixmenu-${line.id}-$key'),
          controlSize: ControlSize.small,
          secondary: chosen != key,
          onPressed: () => onPick(key),
          child: Text(label),
        );
    return Padding(
      key: Key('fixmenu-${line.id}'),
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (final (i, n) in notes.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Text(n, key: Key('ainote-${line.id}-$i'), style: t.caption1),
          ),
        if (notes.isNotEmpty) const SizedBox(height: 3),
        Text('Refine line ${line.id}', key: Key('refine-title-${line.id}'), style: t.headline),
        const SizedBox(height: 2),
        Text("What's wrong?", style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Wrap(spacing: 4, runSpacing: 4, children: [
          for (final k in quickKinds)
            if (k != 'keep_original' || !original.skip) b(k, fixKindText(k)),
          b('edit', 'Edit text, voice or names…'),
          b('describe', 'Describe the problem…'),
        ]),
      ]),
    );
  }
}

/// Settings → "Show AI quality hints in the list": a small neutral marker on a line the AI suggests checking.
/// Clicking it opens the line's Fix menu, where what the AI noticed is said in plain words.
class _AiMarker extends StatelessWidget {
  const _AiMarker({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return MacosTooltip(
      message: 'The AI suggests checking this line. Open Fix to see why.',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Text('◦ AI hint', style: t.caption1.copyWith(color: CupertinoColors.systemGrey)),
        ),
      ),
    );
  }
}

/// A warning above the lines when the speakers could not be identified, or a character has no good voice reference.
class SpeakerNotice extends StatelessWidget {
  const SpeakerNotice({super.key, required this.info});

  final LinesInfo info;

  static const maxVoices = 3;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final sp = info.speakers;
    final voices = [for (final v in info.voices) if (v.warning != null) v];
    if ((sp == null || !sp.hasWarning) && voices.isEmpty) return const SizedBox.shrink();
    const color = Color(0xFFC77700);
    return Container(
      key: const Key('speaker-notice'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: CupertinoColors.systemOrange.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: CupertinoColors.systemOrange.withValues(alpha: 0.4)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (sp != null && sp.hasWarning) ...[
          Text('⚠ ${sp.warningMessage}', key: const Key('speaker-warning'), style: t.caption1.copyWith(color: color)),
          if (sp.warningAction != null) Text('What to do: ${sp.warningAction}', style: t.caption1),
        ],
        for (final v in voices.take(maxVoices))
          Text('⚠ ${v.character}: ${v.warning}', key: Key('voice-warning-${v.character}'),
              style: t.caption1.copyWith(color: color)),
        if (voices.length > maxVoices)
          Text('and ${voices.length - maxVoices} more character(s) without a good voice reference', style: t.caption1),
      ]),
    );
  }
}

/// "From 0:13 to 0:16 (lines 3–5): " — what "Describe the problem" starts with for a picked stretch (video times).
String describePrefill(double from, double to, List<int> ids) {
  final what = ids.isEmpty ? '' : ids.length == 1 ? ' (line ${ids.first})' : ' (lines ${ids.first}–${ids.last})';
  return (to - from).abs() < 0.05 ? 'At ${clock(from)}$what: ' : 'From ${clock(from)} to ${clock(to)}$what: ';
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
              AppButton(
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
          AppButton(key: const Key('edit-save'), controlSize: ControlSize.regular, onPressed: _save, child: const Text('Add fix')),
          if (widget.state.fixes.containsKey(widget.line.id))
            AppButton(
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
          AppButton(controlSize: ControlSize.regular, secondary: true, onPressed: widget.onDone, child: const Text('Cancel')),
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
        color: Brand.strong(context).withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Brand.strong(context).withValues(alpha: 0.2)),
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
            child: ErrorLine('${err.message} ${err.action}', key: const Key('apply-error')),
          ),
        if (n == 0 && state.undo.isNotEmpty) Text('No fixes waiting.', style: t.caption1),
        if (n > 0 || state.undo.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 6, children: [
            if (n > 0)
            AppButton(
              key: const Key('apply'),
              controlSize: ControlSize.regular,
              onPressed: busy || state.applying ? null : controller.apply,
              child: Text(state.applying ? 'Starting…' : 'Apply fixes'),
            ),
            if (state.undo.isNotEmpty)
              AppButton(
                key: const Key('undo'),
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: state.applying ? null : controller.undo,
                child: const Text('Undo'),
              ),
            if (state.fixes.isNotEmpty || state.nameFixes.isNotEmpty)
              AppButton(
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

import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../../../core/ui/tick_box.dart';
import '../../settings/presentation/provider_widgets.dart' show Badge;
import '../../voices/voice_choice.dart';
import '../application/marks.dart';
import '../application/review_controller.dart';
import 'ask_kodama.dart';
import 'quick_fix.dart';

/// The side panel of Watch & review: tabs **Lines** · **Ask Kodama** (M7e: requests in the user's own words) ·
/// **Fixes (n)**. Lines: compact rows (time · character · English), a virtualised list that follows playback and
/// keeps the current line in view; click a row to expand it (original subtitle, Original, Dub, Fix, Mark).
/// Search and a filter (character, marked, AI suggests checking). Fixes: the pending fixes, the estimate and
/// "Apply fixes". A quick fix picked on the seek bar opens above the tabs; "Ask Kodama" from the seek bar or a
/// line's Fix menu opens that tab, prefilled with the time range.
class ReviewPanel extends ConsumerStatefulWidget {
  const ReviewPanel({
    super.key,
    required this.jobId,
    required this.state,
    required this.current,
    required this.onJump,
    required this.onPlayLine,
    required this.busy,
    this.redubbing = false,
    this.quickForm,
    this.atS,
    this.ask,
    this.onAsk,
    this.onQuick,
  });

  /// Open Ask Kodama with this text and time range (a new object each time it is opened).
  final AskPrefill? ask;
  final ValueChanged<AskPrefill>? onAsk;

  /// A quick fix picked for one line (from its Fix menu or one of its flags).
  final void Function(ReviewLine line, String kind)? onQuick;

  /// The details of a seek-bar quick fix, shown above the tabs while open.
  final Widget? quickForm;

  /// The player position (video seconds) for Ask Kodama.
  final double? Function()? atS;

  final String jobId;
  final ReviewState state;

  /// The line playing now (highlighted and kept in view), if any.
  final int? current;
  final ValueChanged<ReviewLine> onJump;
  final void Function(ReviewLine line, {required bool original}) onPlayLine;

  /// A re-dub is running: fixes can still be collected, not applied.
  final bool busy;

  /// That re-dub applies fixes: new ones can be queued ("Apply when this finishes").
  final bool redubbing;

  /// Height of a collapsed line row.
  static const rowHeight = 30.0;

  @override
  ConsumerState<ReviewPanel> createState() => _ReviewPanelState();
}

enum PanelTab { lines, ask, fixes }

class _ReviewPanelState extends ConsumerState<ReviewPanel> {
  PanelTab _tab = PanelTab.lines;
  int? _expanded;
  int? _editing;
  int? _fixMenu;
  final Set<int> _versions = {};
  final _scroll = ScrollController();
  final _search = TextEditingController();
  final _expandedKey = GlobalKey();
  String _query = '';

  /// `all`, `marked`, `fixed`, `ai` or `char:<name>`.
  String _filter = 'all';
  DateTime _userScrolled = DateTime.fromMillisecondsSinceEpoch(0);
  final _askSession = AskSession();

  @override
  void initState() {
    super.initState();
    if (widget.ask case final p?) {
      _askSession.prefill(p);
      _tab = PanelTab.ask;
    }
    // half-typed text saved earlier: open that line's editor again
    if (widget.state.drafts.keys.firstOrNull case final id?) _expanded = _editing = id;
  }

  @override
  void dispose() {
    _askSession.dispose();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(ReviewPanel old) {
    super.didUpdateWidget(old);
    if (widget.ask case final p? when !identical(p, old.ask)) {
      _askSession.prefill(p);
      _tab = PanelTab.ask;
    }
    if (old.current != widget.current && widget.current != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _follow());
    }
  }

  List<ReviewLine> _shown(ReviewState s, Set<int> marks) {
    final q = _query.trim().toLowerCase();
    return [
      for (final l in s.lines.lines)
        if (switch (_filter) {
              'marked' => marks.contains(l.id),
              'fixed' => l.fixed,
              'ai' => s.isFlagged(l),
              final f when f.startsWith('char:') => s.view(l).who == f.substring(5),
              _ => true,
            } &&
            (q.isEmpty ||
                s.view(l).dubText.toLowerCase().contains(q) ||
                l.subText.toLowerCase().contains(q) ||
                s.view(l).who.toLowerCase().contains(q)))
          l,
    ];
  }

  /// Keep the current line in view (not while the user has just scrolled the list by hand).
  void _follow({int? force}) {
    if (!mounted || !_scroll.hasClients || _tab != PanelTab.lines) return;
    if (force == null && DateTime.now().difference(_userScrolled) < const Duration(seconds: 4)) return;
    final shown = _shown(widget.state, ref.read(marksProvider(widget.jobId)));
    final i = shown.indexWhere((l) => l.id == (force ?? widget.current));
    if (i < 0) return;
    const h = ReviewPanel.rowHeight;
    final ei = _expanded == null ? -1 : shown.indexWhere((l) => l.id == _expanded);
    final extra = ei >= 0 && ei < i ? ((_expandedKey.currentContext?.size?.height ?? h) - h) : 0.0;
    final top = i * h + extra;
    final pos = _scroll.position;
    final rowH = i == ei ? (_expandedKey.currentContext?.size?.height ?? h) : h;
    if (top < pos.pixels || top + rowH > pos.pixels + pos.viewportDimension) {
      _scroll.jumpTo((top - pos.viewportDimension / 3).clamp(0.0, pos.maxScrollExtent));
    }
  }

  /// Another filter or search: the list starts from its top.
  void _toTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _tapRow(ReviewLine l) {
    setState(() {
      if (_expanded == l.id) {
        _expanded = null;
        _fixMenu = _editing = null;
      } else {
        _expanded = l.id;
        _fixMenu = _editing = null;
      }
    });
    widget.onJump(l);
  }

  /// A choice in a line's Fix menu: a quick fix, 'edit' (the editor) or 'describe' (Ask Kodama).
  void _choose(ReviewLine l, String choice) {
    setState(() {
      _fixMenu = null;
      _editing = choice == 'edit' ? l.id : null;
    });
    if (choice == 'ask') {
      final off = widget.state.media?.lineOffsetS ?? 0;
      widget.onAsk?.call(askPrefill(l.start + off, l.end + off, [l.id]));
    } else if (choice != 'edit') {
      widget.onQuick?.call(l, choice);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final c = ref.read(reviewProvider(widget.jobId).notifier);
    return LayoutBuilder(builder: (context, box) {
      final h = box.maxHeight.isFinite ? box.maxHeight : MediaQuery.sizeOf(context).height;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        PanelTabs(
          tab: _tab,
          fixes: s.pendingCount,
          onTab: (t) => setState(() => _tab = t),
        ),
        const SizedBox(height: 8),
        if (widget.quickForm != null)
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: (h * 0.45).clamp(90.0, 420.0)),
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                widget.quickForm!,
                const SizedBox(height: 8),
              ]),
            ),
          ),
        Expanded(
          child: switch (_tab) {
            PanelTab.lines => _lines(context, s, c, h),
            PanelTab.ask => AskKodamaTab(jobId: widget.jobId, state: s, session: _askSession, atS: widget.atS),
            PanelTab.fixes => FixesTab(
                state: s,
                busy: widget.busy,
                redubbing: widget.redubbing,
                controller: c,
                onJump: widget.onJump,
                onPlayLine: widget.onPlayLine,
                onEdit: (l) => setState(() {
                  _tab = PanelTab.lines;
                  _expanded = _editing = l.id;
                  _fixMenu = null;
                  widget.onJump(l);
                  WidgetsBinding.instance.addPostFrameCallback((_) => _follow(force: l.id));
                }),
              ),
          },
        ),
      ]);
    });
  }

  Widget _lines(BuildContext context, ReviewState s, Review c, double h) {
    final t = MacosTheme.of(context).typography;
    final marks = ref.watch(marksProvider(widget.jobId));
    final shown = _shown(s, marks);
    final names = ref.watch(prefsProvider.select((p) => p.showNames));
    final chars = {for (final l in s.lines.lines) s.view(l).who}.toList();
    final filters = <String, String>{
      'all': 'All lines (${s.lines.lines.length})',
      'marked': 'Marked (${marks.length})',
      'fixed': 'Fixed (${s.lines.lines.where((l) => l.fixed).length})',
      if (s.flaggedCount > 0 || _filter == 'ai') 'ai': 'AI suggests checking (${s.flaggedCount})',
      if (names)
        for (final ch in chars) 'char:$ch': ch,
      'names': names ? 'Hide character names' : 'Show character names', // v1.0.5: for every video
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ConstrainedBox(
        constraints: BoxConstraints(maxHeight: (h * 0.22).clamp(44.0, 160.0)),
        child: SingleChildScrollView(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (s.clarity case final cl? when cl.proposals.isNotEmpty) ShortenedNotice(count: cl.proposals.length, controller: c),
            SpeakerNotice(info: s.lines, onOpenFixes: () => setState(() => _tab = PanelTab.fixes)),
            if (s.lines.voicesNote case final n?) VoicesNoteLine(note: n, seriesId: s.lines.seriesId, jobId: widget.jobId, state: s),
            if (s.lines.lines.any((l) => l.revoice))
              RevoiceNotice(
                jobId: widget.jobId,
                onRevoice: () => ref.read(reviewProvider(widget.jobId).notifier).revoice(),
              ),
            if (s.lines.improve != null)
              ImproveNotice(
                jobId: widget.jobId,
                offer: s.lines.improve!,
                onImprove: () => ref.read(reviewProvider(widget.jobId).notifier).improve(),
              ),
          ]),
        ),
      ),
      const SizedBox(height: 6),
      Row(children: [
        Expanded(
          child: MacosSearchField<void>(
            key: const Key('line-search'),
            controller: _search,
            placeholder: 'Search lines',
            onChanged: (v) => setState(() {
              _query = v;
              _toTop();
            }),
          ),
        ),
        const SizedBox(width: 6),
        MenuPick<String>(
          key: const Key('line-filter'),
          icon: CupertinoIcons.line_horizontal_3_decrease,
          tooltip: 'Show only some lines',
          items: filters,
          value: _filter,
          label: _filter == 'all' ? 'All' : filters[_filter] ?? 'All',
          onChanged: (f) => setState(() {
            if (f == 'names') {
              ref.read(prefsProvider.notifier).setShowNames(!names);
              if (names && _filter.startsWith('char:')) _filter = 'all';
              return;
            }
            _filter = f;
            _toTop();
            if (f == 'ai') c.setOnlyFlagged(true);
            if (f != 'ai' && s.onlyFlagged) c.setOnlyFlagged(false);
          }),
        ),
        if (s.lines.dubbed)
          IconBtn(
            key: const Key('ask-open'),
            icon: CupertinoIcons.text_bubble,
            tooltip: 'Ask Kodama in your own words',
            onPressed: () => setState(() => _tab = PanelTab.ask),
          ),
      ]),
      const SizedBox(height: 6),
      Expanded(
        child: shown.isEmpty
            ? Center(
                child: Text(
                  _query.isNotEmpty ? 'No line matches "$_query".' : _filter == 'all' ? 'No lines.' : 'No lines here.',
                  style: t.body,
                ),
              )
            : NotificationListener<UserScrollNotification>(
                onNotification: (_) {
                  _userScrolled = DateTime.now();
                  return false;
                },
                child: ListView.builder(
                  key: const Key('lines'),
                  controller: _scroll,
                  itemCount: shown.length,
                  itemBuilder: (context, i) {
                    final l = shown[i];
                    final open = _expanded == l.id;
                    return _LineRow(
                      key: Key('line-${l.id}'),
                      boxKey: open ? _expandedKey : null,
                      line: s.view(l),
                      original: l,
                      state: s,
                      current: widget.current == l.id,
                      expanded: open,
                      marked: marks.contains(l.id),
                      editing: _editing == l.id,
                      fixMenu: _fixMenu == l.id,
                      afterDubEnd: s.media?.partial == true &&
                          s.media?.dubEndS != null &&
                          l.start + s.media!.lineOffsetS >= s.media!.dubEndS!,
                      onTap: () => _tapRow(l),
                      onPlay: (original) => widget.onPlayLine(l, original: original),
                      onFix: () => setState(() {
                        _fixMenu = _fixMenu == l.id || _editing == l.id ? null : l.id;
                        _editing = null;
                      }),
                      onMark: () => ref.read(marksProvider(widget.jobId).notifier).toggle(l.id),
                      onMarker: () => setState(() {
                        _expanded = l.id;
                        _fixMenu = l.id;
                        _editing = null;
                      }),
                      onFixMenu: (choice) => _choose(l, choice),
                      onDone: () => setState(() => _editing = null),
                      controller: c,
                      versionsOpen: _versions.contains(l.id),
                      onVersions: () =>
                          setState(() => _versions.contains(l.id) ? _versions.remove(l.id) : _versions.add(l.id)),
                      jobId: widget.jobId,
                      showNames: names,
                    );
                  },
                ),
              ),
      ),
      if (s.pendingCount > 0)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(children: [
            Icon(CupertinoIcons.pencil, size: 13, color: Brand.working),
            const SizedBox(width: 6),
            Expanded(
              child: Text('${s.pendingCount} fix${s.pendingCount == 1 ? '' : 'es'} waiting',
                  key: const Key('lines-pending'), style: t.caption1),
            ),
            AppButton(
              key: const Key('open-fixes'),
              controlSize: ControlSize.small,
              secondary: true,
              onPressed: () => setState(() => _tab = PanelTab.fixes),
              child: const Text('Review fixes'),
            ),
          ]),
        ),
    ]);
  }
}

/// The three tabs at the top of the side panel.
class PanelTabs extends StatelessWidget {
  const PanelTabs({super.key, required this.tab, required this.fixes, required this.onTab});

  final PanelTab tab;
  final int fixes;
  final ValueChanged<PanelTab> onTab;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final strong = Brand.strong(context);
    Widget one(PanelTab p, String label, Widget? lead) {
      final on = p == tab;
      return Expanded(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            key: Key('tab-${p.name}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => onTab(p),
            child: Container(
              height: 28,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: on ? Brand.card(context) : null,
                borderRadius: Btn.radius,
                boxShadow: on ? const [BoxShadow(color: Color(0x1A000000), blurRadius: 2, offset: Offset(0, 1))] : null,
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (lead != null) ...[lead, const SizedBox(width: 5)],
                Flexible(
                  child: Text(label,
                      overflow: TextOverflow.ellipsis,
                      style: t.caption1.copyWith(
                          fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                          color: on ? strong : strong.withValues(alpha: 0.7))),
                ),
              ]),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(color: strong.withValues(alpha: 0.06), borderRadius: const BorderRadius.all(Radius.circular(8))),
      child: Row(children: [
        one(PanelTab.lines, 'Lines', null),
        // the Kodama two-arc mark is reserved for Ask Kodama (no sparkle icons)
        one(PanelTab.ask, 'Ask Kodama', const KodamaMark(size: 14)),
        one(PanelTab.fixes, fixes > 0 ? 'Fixes ($fixes)' : 'Fixes', const Icon(CupertinoIcons.pencil, size: 13)),
      ]),
    );
  }
}

/// One line: a compact row (time · character · English) that expands on click.
class _LineRow extends StatelessWidget {
  const _LineRow({
    super.key,
    required this.boxKey,
    required this.line,
    required this.original,
    required this.state,
    required this.current,
    required this.expanded,
    required this.marked,
    required this.editing,
    required this.fixMenu,
    required this.afterDubEnd,
    required this.onTap,
    required this.onPlay,
    required this.onFix,
    required this.onMark,
    required this.onMarker,
    required this.onFixMenu,
    required this.onDone,
    required this.controller,
    required this.versionsOpen,
    required this.onVersions,
    required this.jobId,
    this.showNames = true,
  });

  final bool showNames;

  final Key? boxKey;
  final ReviewLine line, original;
  final ReviewState state;
  final bool current, expanded, marked, editing, fixMenu, afterDubEnd, versionsOpen;
  final VoidCallback onTap, onFix, onMark, onMarker, onDone, onVersions;
  final ValueChanged<bool> onPlay;
  final ValueChanged<String> onFixMenu;
  final Review controller;
  final String jobId;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final t = theme.typography;
    final l = line;
    final strong = Brand.strong(context);
    final dim = Brand.grey;
    final text = l.skip ? '(the original voice is kept)' : l.dubText;
    final row = MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        key: Key('jump-${l.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          height: ReviewPanel.rowHeight,
          child: Row(children: [
            Container(width: 3, color: current ? strong : const Color(0x00000000)),
            const SizedBox(width: 7),
            SizedBox(
              width: 40,
              child: Text(clock(l.start),
                  style: t.caption1.copyWith(color: dim, fontFeatures: const [FontFeature.tabularFigures()])),
            ),
            if (showNames) ...[
              SizedBox(
                width: 78,
                child: Text(l.who,
                    key: Key('char-${l.id}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
              ),
              const SizedBox(width: 6),
            ],
            Expanded(
              child: expanded
                  ? const SizedBox.shrink()
                  : Text(text, key: Key('dub-${l.id}'), maxLines: 1, overflow: TextOverflow.ellipsis, style: t.body),
            ),
            if (afterDubEnd)
              MacosTooltip(
                message: 'Not dubbed yet',
                child: Icon(CupertinoIcons.hourglass, key: Key('notdubbed-${l.id}'), size: 12, color: Brand.warning),
              ),
            // one status icon: fix waiting · fixed (orange: a possible problem remains) · possible problem
            if (l.pending)
              MacosTooltip(
                message: 'Fix waiting',
                child: Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Icon(CupertinoIcons.pencil, key: Key('pending-${l.id}'), size: 12, color: Brand.working),
                ),
              )
            else if (l.fixed)
              MacosTooltip(
                message: 'Fixed · ${l.versions} earlier version${l.versions == 1 ? '' : 's'}'
                    '${state.problem(original) ? ' · a possible problem remains' : ''}',
                child: Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: FixedIcon(key: Key('fixed-${l.id}'), problem: state.problem(original)),
                ),
              )
            else if (state.problem(original))
              _ProblemMarker(key: Key('problem-${l.id}'), onTap: onMarker)
            else if (l.lowerGrade)
              MacosTooltip(
                message: 'Written by a ${gradeLabel(l.scriptGrade).toLowerCase()} language model; it can be improved',
                child: Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Icon(CupertinoIcons.arrow_up_circle, key: Key('lower-${l.id}'), size: 12, color: dim),
                ),
              ),
            if (marked)
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Icon(CupertinoIcons.bookmark_fill, key: Key('marked-${l.id}'), size: 11, color: strong),
              ),
            const SizedBox(width: 8),
          ]),
        ),
      ),
    );
    return Container(
      key: boxKey,
      decoration: BoxDecoration(
        color: current
            ? strong.withValues(alpha: 0.07)
            : expanded
            ? Brand.card(context)
            : null,
      ),
      // a line, not a border: a border would add to the row's height (rows must be exactly rowHeight to follow)
      foregroundDecoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.dividerColor.withValues(alpha: 0.5), width: 0.5)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        row,
        if (expanded) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(l.subText, key: Key('sub-${l.id}'), style: t.caption1.copyWith(color: dim)),
              const SizedBox(height: 2),
              Text(text, key: Key('dub-${l.id}'), style: t.body),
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
              if (afterDubEnd || l.skip) ...[
                const SizedBox(height: 4),
                Wrap(spacing: 4, children: [
                  if (l.skip) Badge('Original voice', Brand.grey),
                  if (afterDubEnd) Badge('Not dubbed yet', Brand.warning),
                ]),
              ],
              const SizedBox(height: 6),
              Wrap(spacing: 4, runSpacing: 4, children: [
                AppButton(
                  key: Key('play-orig-${l.id}'),
                  controlSize: ControlSize.small,
                  secondary: true,
                  icon: CupertinoIcons.play_fill,
                  onPressed: () => onPlay(true),
                  child: const Text('Original'),
                ),
                if (!original.skip)
                  AppButton(
                    key: Key('play-dub-${l.id}'),
                    controlSize: ControlSize.small,
                    secondary: true,
                    icon: CupertinoIcons.play_fill,
                    onPressed: () => onPlay(false),
                    child: const Text('Dub'),
                  ),
                if (state.locked(l.id))  // in the re-dub running now: locked until it is done
                  AppButton(
                    key: Key('locked-${l.id}'),
                    controlSize: ControlSize.small,
                    secondary: true,
                    onPressed: null,
                    child: const Text('Re-dubbing…'),
                  )
                else
                  AppButton(
                    key: Key('fix-${l.id}'),
                    controlSize: ControlSize.small,
                    secondary: !(editing || fixMenu),
                    icon: editing || fixMenu ? CupertinoIcons.xmark : CupertinoIcons.pencil,
                    onPressed: onFix,
                    child: Text(editing || fixMenu ? 'Close' : 'Fix'),
                  ),
                IconBtn(
                  key: Key('mark-${l.id}'),
                  controlSize: ControlSize.small,
                  icon: marked ? CupertinoIcons.bookmark_fill : CupertinoIcons.bookmark,
                  tooltip: marked ? 'Unmark this line (M)' : 'Mark this line to look at later (M)',
                  selected: marked,
                  onPressed: onMark,
                ),
                if (l.versions > 0)
                  TextBtn(
                    key: Key('versions-${l.id}'),
                    icon: CupertinoIcons.clock,
                    label: versionsOpen ? 'Hide earlier' : 'Earlier (${l.versions})',
                    onPressed: onVersions,
                  ),
              ]),
            ]),
          ),
          if (fixMenu)
            _FixMenu(
              line: l,
              original: original,
              suggested: state.suggestion(original),
              preselect: null,
              onPick: onFixMenu,
              onSuggested: (f) {
                controller.addFixes({l.id: LineFix.fromChange({...f.fields, 'suggested': f.label})});
                onFix(); // closes the menu: the fix is in Fixes now
              },
            ),
          if (versionsOpen) LineVersions(jobId: jobId, line: l),
          if (editing)
            _Editor(key: Key('editor-${l.id}'), line: l, original: original, state: state, controller: controller, onDone: onDone),
          const SizedBox(height: 4),
        ],
      ]),
    );
  }
}

/// A small neutral circle on a line with a possible problem (not fixed yet). Clicking it opens the line's Fix menu:
/// what may be wrong in plain words and the suggested fix.
class _ProblemMarker extends StatelessWidget {
  const _ProblemMarker({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MacosTooltip(
      message: 'Possible problem',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 4),
            child: Icon(CupertinoIcons.circle, size: 9, color: Brand.grey),
          ),
        ),
      ),
    );
  }
}

/// "tomorrow at 09:00" / "at 17:30" / "on 7 Dec at 09:00": a reset time on this Mac's clock.
String localTime(DateTime at, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final a = at.toLocal();
  final hm = '${a.hour.toString().padLeft(2, '0')}:${a.minute.toString().padLeft(2, '0')}';
  final today = DateTime(n.year, n.month, n.day);
  final day = DateTime(a.year, a.month, a.day).difference(today).inDays;
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return switch (day) {
    0 => 'at $hm',
    1 => 'tomorrow at $hm',
    _ => 'on ${a.day} ${months[a.month - 1]} at $hm',
  };
}

/// A warning above the lines when the speakers could not be named, or a character has no good voice reference;
/// in plain words, with the technical words behind "Details". When Gemini's free daily limit was the reason it
/// says when Kodama names them by itself; once it has, it offers to re-dub only the lines whose voice changed.
class SpeakerNotice extends StatefulWidget {
  const SpeakerNotice({super.key, required this.info, this.onOpenFixes});

  final LinesInfo info;
  final VoidCallback? onOpenFixes;

  static const maxVoices = 3;

  @override
  State<SpeakerNotice> createState() => _SpeakerNoticeState();
}

class _SpeakerNoticeState extends State<SpeakerNotice> {
  bool _details = false;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final sp = widget.info.speakers;
    final voices = [for (final v in widget.info.voices) if (v.warning != null) v];
    final again = sp?.namedAgain ?? const <int>[];
    if ((sp == null || !sp.hasWarning) && voices.isEmpty && again.isEmpty) return const SizedBox.shrink();
    final color = Brand.warningText;
    String? action = sp?.warningAction;
    if (sp != null && sp.quota && sp.retryAt != null) {
      final when = sp.retryAt!.isAfter(DateTime.now()) ? ' (${localTime(sp.retryAt!)})' : ' (in a moment)';
      action = 'Kodama will name them automatically after it resets$when, or set them yourself with Fix → Wrong voice.';
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (again.isNotEmpty)
        Container(
          key: const Key('named-again'),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(color: Brand.strong(context).withValues(alpha: 0.05), borderRadius: Btn.radius),
          child: Row(children: [
            Expanded(
              child: Text(
                'Speakers were named automatically. ${again.length} line${again.length == 1 ? '' : 's'} get'
                '${again.length == 1 ? 's' : ''} another voice; only ${again.length == 1 ? 'it is' : 'they are'} re-dubbed.',
                style: t.caption1,
              ),
            ),
            if (widget.onOpenFixes != null)
              AppButton(
                key: const Key('named-again-review'),
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: widget.onOpenFixes,
                child: const Text('Review in Fixes'),
              ),
          ]),
        ),
      if ((sp != null && sp.hasWarning) || voices.isNotEmpty)
        Container(
          key: const Key('speaker-notice'),
          margin: EdgeInsets.only(top: again.isEmpty ? 0 : 6),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: Brand.warning.withValues(alpha: 0.08),
            borderRadius: Btn.radius,
            border: Border.all(color: Brand.warning.withValues(alpha: 0.4)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (sp != null && sp.hasWarning) ...[
              Text('⚠ ${sp.warningMessage}', key: const Key('speaker-warning'), style: t.caption1.copyWith(color: color)),
              if (action != null) Text(action, key: const Key('speaker-action'), style: t.caption1),
              if (sp.warningDetails != null) ...[
                TextBtn(
                  key: const Key('speaker-details-toggle'),
                  label: _details ? 'Hide details' : 'Details',
                  onPressed: () => setState(() => _details = !_details),
                ),
                if (_details)
                  Text(sp.warningDetails!,
                      key: const Key('speaker-details'), style: t.caption1.copyWith(color: Brand.grey)),
              ],
            ],
            for (final v in voices.take(SpeakerNotice.maxVoices))
              Text('⚠ ${v.character}: ${v.warning}',
                  key: Key('voice-warning-${v.character}'), style: t.caption1.copyWith(color: color)),
            if (voices.length > SpeakerNotice.maxVoices)
              Text('and ${voices.length - SpeakerNotice.maxVoices} more character(s) without a good voice reference',
                  style: t.caption1),
          ]),
        ),
    ]);
  }
}

/// The Fixes tab: every pending fix (click one to go there), the estimate and Apply / Undo / Discard.
class FixesTab extends StatelessWidget {
  const FixesTab({
    super.key,
    required this.state,
    required this.busy,
    this.redubbing = false,
    required this.controller,
    required this.onJump,
    required this.onPlayLine,
    required this.onEdit,
  });

  final ReviewState state;
  final bool busy, redubbing;
  final Review controller;
  final ValueChanged<ReviewLine> onJump;
  final void Function(ReviewLine line, {required bool original}) onPlayLine;

  /// Open the line's editor in Lines.
  final ValueChanged<ReviewLine> onEdit;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final s = state;
    final byId = {for (final l in s.lines.lines) l.id: l};
    final ids = s.redubIds;
    // M8b: lines the GPU could not dub (they keep the original audio); a re-dub tries them again
    final failed = [for (final l in s.lines.lines) if (l.failed && !ids.contains(l.id)) l];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(
        child: ids.isEmpty && s.nameFixes.isEmpty && failed.isEmpty && s.styleFix == null && s.runIds.isEmpty &&
                s.runNames.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text('No fixes yet. Open a line and choose Fix, or drag across the seek bar.',
                      key: const Key('no-fixes'), textAlign: TextAlign.center, style: t.caption1),
                ),
              )
            : ListView(key: const Key('fixes'), children: [
                // the re-dub running now: each fix by its own name, "Re-dubbing…", locked
                for (final e in s.runNames.entries)
                  _FixRow(
                    key: Key('fixrow-run-name-${e.key}'),
                    what: 'Say "${e.key}" as "${e.value ?? e.key}" (whole series)',
                    status: 'Re-dubbing…',
                    onTap: null,
                  ),
                for (final id in [...s.runIds]..sort())
                  if (byId[id] case final l?)
                    _FixRow(
                      key: Key('fixrow-run-$id'),
                      time: clock(l.start),
                      who: l.character,
                      what: _what(l, l, s, fix: s.runFixes[id]),
                      status: 'Re-dubbing…',
                      onTap: () => onJump(l),
                    ),
                if (failed.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 2),
                    child: Text("Couldn't dub these lines (${failed.length}), so they keep the original audio. "
                        'Open one and choose Fix to try again.',
                        key: const Key('not-dubbed-head'), style: t.caption1.copyWith(color: Brand.warningText)),
                  ),
                  for (final l in failed)
                    _FixRow(
                      key: Key('fixrow-failed-${l.id}'),
                      time: clock(l.start),
                      who: s.view(l).character,
                      what: "Couldn't dub this line",
                      onTap: () => onJump(l),
                    ),
                ],
                if (s.styleFix case final st?)
                  Row(children: [
                    Expanded(
                      child: _FixRow(
                        key: const Key('fixrow-style'),
                        what: 'Translation style: ${st.summary} (whole series)',
                        onTap: null,
                      ),
                    ),
                    IconBtn(
                      key: const Key('fixrow-style-remove'),
                      icon: CupertinoIcons.xmark,
                      tooltip: 'Remove this fix',
                      controlSize: ControlSize.small,
                      onPressed: controller.dropStyle,
                    ),
                  ]),
                for (final e in s.nameFixes.entries)
                  _FixRow(
                    key: Key('fixrow-name-${e.key}'),
                    what: 'Say "${e.key}" as "${e.value ?? e.key}" (whole series)',
                    onTap: null,
                  ),
                for (final id in ({...ids, ...s.fixes.keys}.toList()..sort())) // + new names (labels, no re-dub)
                  if (byId[id] case final l?)
                    _FixRow(
                      key: Key('fixrow-$id'),
                      time: clock(l.start),
                      who: s.view(l).who,
                      what: _what(l, s.view(l), s),
                      onTap: () => onJump(l),
                      actions: [
                        TextBtn(
                          key: Key('fixrow-orig-$id'),
                          icon: CupertinoIcons.play_fill,
                          label: 'Original',
                          onPressed: () => onPlayLine(l, original: true),
                        ),
                        if (!l.skip && !l.failed)
                          TextBtn(
                            key: Key('fixrow-dub-$id'),
                            icon: CupertinoIcons.play_fill,
                            label: 'Current dub',
                            onPressed: () => onPlayLine(l, original: false),
                          ),
                        TextBtn(
                          key: Key('fixrow-edit-$id'),
                          icon: CupertinoIcons.pencil,
                          label: 'Edit',
                          onPressed: () => onEdit(l),
                        ),
                        if (s.fixes.containsKey(id))
                          IconBtn(
                            key: Key('fixrow-remove-$id'),
                            icon: CupertinoIcons.xmark,
                            tooltip: 'Remove this fix',
                            controlSize: ControlSize.small,
                            onPressed: () => controller.removeFix(id),
                          ),
                      ],
                    ),
              ]),
      ),
      _ApplyBar(state: s, busy: busy, redubbing: redubbing, controller: controller),
    ]);
  }

  /// What will change, by the fix buttons' names: `Re-dub with more time` · `Re-dub in Yujin's voice` ·
  /// `Wrong words → "See you later, Haru."`.
  static String _what(ReviewLine o, ReviewLine v, ReviewState s, {LineFix? fix}) {
    final f = fix ?? s.fixes[o.id];
    final take = f == null || !f.hasTake
        ? null
        : f.voiceBank == true
            ? "Re-dub in ${v.character ?? 'the character'}'s voice"
            : f.moreRoom == true
                ? 'Re-dub with more time'
                : f.strongerEmotion == true || f.emotionFrom != null
                    ? 'Re-dub with stronger emotion${f.emotionFrom != null ? ' (like line ${f.emotionFrom})' : ''}'
                    : f.newTake == true
                        ? 'Re-dub (new take)'
                        : null;
    final parts = <String>[
      if (f?.suggested case final label? when f!.dubText != null) '$label → "${f.dubText ?? v.dubText}"'
      else if (f?.dubText != null) 'Wrong words → "${f!.dubText ?? v.dubText}"',
      if (f?.character != null || (f == null && o.pending && s.lines.speakers?.namedAgain.contains(o.id) == true))
        'Wrong voice → ${v.character ?? 'Unknown'}',
      if (f?.skip == true) f?.suggested ?? 'Keep the original voice',
      if (f?.skip == false) 'Dub again',
      if (f?.emotion != null) 'Emotion → ${f!.emotion}',
      ?take,
      if (f?.lowerOriginal == true) 'Lower the original voice',
      if (f?.lowerOriginal == false) 'Original voice back to normal',
    ];
    if (parts.isEmpty) parts.add(o.pending || fix != null ? 'Re-dub this line' : 'a name in this line sounds different');
    return parts.join(' · ');
  }
}

class _FixRow extends StatelessWidget {
  const _FixRow(
      {super.key, this.time, this.who, required this.what, required this.onTap, this.actions = const [], this.status});

  final String? time, who;

  /// "Re-dubbing…" next to a fix of the re-dub running now.
  final String? status;
  final String what;
  final VoidCallback? onTap;

  /// Play original / current dub, Edit, Remove: on their own line under the text, so a narrow panel never overflows.
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return MouseRegion(
      cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: MacosTheme.of(context).dividerColor.withValues(alpha: 0.5), width: 0.5)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: EdgeInsets.only(top: 2, right: 6),
                child: Icon(CupertinoIcons.pencil, size: 12, color: Brand.working),
              ),
              if (time != null)
                SizedBox(
                  width: 40,
                  child: Text(time!,
                      style: t.caption1.copyWith(
                          color: Brand.grey, fontFeatures: const [FontFeature.tabularFigures()])),
                ),
              if (who != null)
                SizedBox(
                  width: 78,
                  child: Text(who!, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
                ),
              Expanded(
                child: status == null
                    ? Text(what, style: t.caption1)
                    : Text.rich(TextSpan(children: [
                        TextSpan(text: what),
                        TextSpan(text: '  $status', style: TextStyle(color: Brand.working, fontStyle: FontStyle.italic)),
                      ]), style: t.caption1),
              ),
            ]),
            if (actions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 18, top: 4),
                child: Wrap(spacing: 4, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center, children: actions),
              ),
          ]),
        ),
      ),
    );
  }
}

/// "3 fixes waiting · About 9 min …   Apply fixes   Undo   Discard".
class _ApplyBar extends StatelessWidget {
  const _ApplyBar({required this.state, required this.busy, this.redubbing = false, required this.controller});

  final ReviewState state;
  final bool busy;

  /// A re-dub of fixes runs: "Apply when this finishes" queues these.
  final bool redubbing;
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
        borderRadius: Btn.radius,
        border: Border.all(color: Brand.strong(context).withValues(alpha: 0.15)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (n > 0) ...[
          Text('$n fix${n == 1 ? '' : 'es'} waiting · ${state.redubIds.length} line${state.redubIds.length == 1 ? '' : 's'} to re-dub',
              key: const Key('pending-count'), style: t.headline),
          const SizedBox(height: 2),
          Text(
            redubbing
                ? state.queuedIds.isNotEmpty
                    ? 'These start by themselves when the re-dub running now finishes.'
                    : 'A re-dub is running. Apply these when it finishes, or now: they start by themselves after it.'
                : busy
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
                onPressed: state.applying
                    ? null
                    : redubbing
                    ? () => controller.apply(after: true)
                    : busy
                    ? null
                    : controller.apply,
                child: Text(state.applying
                    ? 'Starting…'
                    : redubbing
                    ? 'Apply when this finishes'
                    : 'Apply fixes'),
              ),
            if (state.undo.isNotEmpty)
              AppButton(
                key: const Key('undo'),
                controlSize: ControlSize.regular,
                secondary: true,
                icon: CupertinoIcons.arrow_uturn_left,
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

/// "Fix…" of one line: the quick fixes, the editor, "Describe the problem…".
class _FixMenu extends StatelessWidget {
  const _FixMenu({
    required this.line,
    required this.original,
    required this.suggested,
    required this.preselect,
    required this.onPick,
    required this.onSuggested,
  });

  final ReviewLine line, original;
  final SuggestedFix? suggested;
  final String? preselect;
  final ValueChanged<String> onPick;
  final ValueChanged<SuggestedFix> onSuggested;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final suggested = this.suggested;
    final problems = problemsLine(original) ?? (suggested != null ? 'Possible problem: shortened too much' : null);
    // a chip is highlighted only when the user picked it (the suggested fix is its own button)
    final chosen = preselect;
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
        if (problems != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(problems, key: Key('problems-${line.id}'), style: t.caption1),
          ),
        if (suggested != null && suggested.label.isNotEmpty && !line.pending)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                Text('Suggested fix:', style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
                AppButton(
                  key: Key('suggested-${line.id}'),
                  controlSize: ControlSize.small,
                  icon: CupertinoIcons.pencil,
                  onPressed: () => onSuggested(suggested),
                  child: Text(suggested.label),
                ),
              ]),
              if (suggested.reason case final why?)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(why,
                      key: Key('suggested-why-${line.id}'),
                      style: t.caption1.copyWith(color: Brand.grey)),
                ),
            ]),
          ),
        Text('Fix line ${line.id}', key: Key('fix-title-${line.id}'), style: t.headline),
        const SizedBox(height: 2),
        Text("What's wrong?", style: t.caption1.copyWith(fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Wrap(spacing: 4, runSpacing: 4, children: [
          for (final k in quickKinds)
            if (k != 'keep_original' || !original.skip) b(k, fixKindText(k)),
          b('edit', 'Edit text, voice or names…'),
          b('ask', 'Ask Kodama'),
        ]),
      ]),
    );
  }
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
  late final _text = TextEditingController(text: widget.state.drafts[widget.line.id] ?? widget.line.dubText)
    ..addListener(_typed);
  Timer? _draftTimer;

  /// Half-typed text is saved in the engine ~1 s after typing stops (restored after a quit, a crash or a restart).
  void _typed() {
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(seconds: 1), _saveDraft);
  }

  void _saveDraft() {
    final t = _text.text;
    widget.controller.saveDraft(widget.line.id, t.trim() == widget.line.dubText.trim() ? null : t);
  }

  void _close() {
    _draftTimer?.cancel();
    widget.controller.saveDraft(widget.line.id, null);
    widget.onDone();
  }
  late String? _character = widget.line.character;
  late bool _skip = widget.line.skip;
  late final Map<String, TextEditingController> _say = {
    for (final n in _names) n.name: TextEditingController(text: widget.state.nameFixes[n.name] ?? n.say),
  };

  List<NameInfo> get _names => widget.state.names.where((n) => n.lines.contains(widget.line.id)).toList();

  @override
  void dispose() {
    if (_draftTimer?.isActive ?? false) {
      _draftTimer!.cancel();
      try {
        _saveDraft(); // leaving mid-typing: keep what was typed
      } catch (_) {
        // the review screen is already gone
      }
    }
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
    _close();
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
        MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, key: const Key('edit-text'), controller: _text, maxLines: 3, minLines: 1, enabled: !_skip),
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
              child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, key: Key('edit-say-${n.name}'), controller: _say[n.name]!, placeholder: n.name),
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
                _close();
              },
              child: const Text('Undo fix'),
            ),
          AppButton(controlSize: ControlSize.regular, secondary: true, onPressed: _close, child: const Text('Cancel')),
        ]),
      ]),
    );
  }
}

/// M7e: the improve estimate (`GET /v1/jobs/{id}/improve`), read when the offer shows.
final improveEstimateProvider = FutureProvider.autoDispose.family<ImproveOffer?, String>((ref, jobId) async {
  final api = ref.watch(engineApiProvider);
  try {
    return await api?.improveOffer(jobId);
  } on ApiError {
    return null;
  }
});

/// M7e: "Improve n lines with the best model?" — lines a lower-grade model wrote while the best one was busy, offered
/// once a better model answers again; a re-dub of only those lines, never by itself.
/// "Fixed": a small grey pencil with a check (a line that was re-dubbed or reverted).
class FixedIcon extends StatelessWidget {
  const FixedIcon({super.key, this.problem = false});

  /// A possible problem remains after the fix: orange instead of grey.
  final bool problem;

  @override
  Widget build(BuildContext context) {
    final grey = problem ? Brand.warning : Brand.grey;
    return SizedBox(
      width: 14,
      height: 13,
      child: Stack(children: [
        Positioned(left: 0, top: 0, child: Icon(CupertinoIcons.pencil, size: 11, color: grey)),
        Positioned(right: 0, bottom: 0, child: Icon(CupertinoIcons.checkmark_alt, size: 8, color: grey)),
      ]),
    );
  }
}

/// Characters with too little speech of their own got a matching voice: ONE grey line (not a warning) + "Change…",
/// which opens the voice choice of that character (a menu first when there are several).
class VoicesNoteLine extends StatelessWidget {
  const VoicesNoteLine({super.key, required this.note, required this.seriesId, required this.jobId, required this.state});

  final VoicesNote note;
  final String? seriesId;
  final String jobId;
  final ReviewState state;

  void _open(BuildContext context, String character) => showVoiceChoice(context,
      seriesId: seriesId!,
      character: character,
      jobId: jobId,
      lineIds: [for (final l in state.lines.lines) if (l.character == character) l.id]);

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = Brand.grey;
    return Padding(
      key: const Key('voices-note'),
      padding: const EdgeInsets.only(bottom: 4),
      child: Wrap(spacing: 6, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Text(note.message, style: t.caption1.copyWith(color: dim)),
        if (seriesId != null && note.characters.length == 1)
          TextBtn(key: const Key('voices-note-change'), label: 'Change…', onPressed: () => _open(context, note.characters.first))
        else if (seriesId != null && note.characters.isNotEmpty)
          MenuPick<String>(
            key: const Key('voices-note-change'),
            icon: CupertinoIcons.person_crop_circle,
            tooltip: 'Choose another voice for one of them',
            items: {for (final c in note.characters) c: c},
            label: 'Change…',
            onChanged: (c) => _open(context, c),
          ),
      ]),
    );
  }
}

/// Older dubs: "n lines were shortened too much. Rewrite them?" (once per job): Rewrite adds the engine's proposals to
/// Fixes (nothing runs until Apply fixes); Dismiss hides it for this job.
class ShortenedNotice extends StatelessWidget {
  const ShortenedNotice({super.key, required this.count, required this.controller});

  final int count;
  final Review controller;

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Container(
      key: const Key('shortened-offer'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(color: Brand.card(context), borderRadius: Btn.radius),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('$count line${count == 1 ? ' was' : 's were'} shortened too much. Rewrite ${count == 1 ? 'it' : 'them'}?',
            key: const Key('shortened-text'), style: t.caption1),
        const SizedBox(height: 6),
        Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          AppButton(
            key: const Key('shortened-rewrite'),
            controlSize: ControlSize.small,
            onPressed: controller.rewriteShortened,
            child: const Text('Rewrite'),
          ),
          TextBtn(key: const Key('shortened-dismiss'), label: 'Dismiss', onPressed: controller.dismissClarity),
        ]),
      ]),
    );
  }
}

final revoiceOfferProvider = FutureProvider.autoDispose.family<RevoiceOffer?, String>((ref, jobId) async {
  final api = ref.watch(engineApiProvider);
  try {
    return await api?.revoiceOffer(jobId);
  } on ApiError {
    return null;
  }
});

/// v1.0.5: an older dub whose voices were chosen by speaker names: "Re-voice with original voices", the GPU estimate
/// shown first; only lines whose voice reference changes are made again.
class RevoiceNotice extends ConsumerStatefulWidget {
  const RevoiceNotice({super.key, required this.jobId, required this.onRevoice});

  final String jobId;
  final Future<bool> Function() onRevoice;

  @override
  ConsumerState<RevoiceNotice> createState() => _RevoiceNoticeState();
}

class _RevoiceNoticeState extends ConsumerState<RevoiceNotice> {
  bool _hidden = false, _busy = false;

  @override
  Widget build(BuildContext context) {
    final o = ref.watch(revoiceOfferProvider(widget.jobId)).value;
    if (_hidden || o == null || o.count == 0) return const SizedBox.shrink();
    final t = MacosTheme.of(context).typography;
    final n = '${o.count} line${o.count == 1 ? '' : 's'}';
    final est = o.estimate?.summary ?? '';
    return Padding(
      key: const Key('revoice-offer'),
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '$n got ${o.count == 1 ? 'its' : 'their'} voice from a speaker name, which can be wrong. '
            'Re-voice with original voices${est.isEmpty ? '' : ': ${est[0].toUpperCase()}${est.substring(1)} of GPU time'}'
            '. Only lines whose voice changes are made again.',
            key: const Key('revoice-text'),
            style: t.caption1,
          ),
          AppButton(
            key: const Key('revoice-go'),
            controlSize: ControlSize.small,
            onPressed: _busy
                ? null
                : () async {
                    setState(() => _busy = true);
                    final ok = await widget.onRevoice();
                    if (mounted) setState(() => _busy = false);
                    if (ok && mounted) setState(() => _hidden = true);
                  },
            child: const Text('Re-voice with original voices'),
          ),
          TextBtn(key: const Key('revoice-later'), label: 'Not now', onPressed: () => setState(() => _hidden = true)),
        ],
      ),
    );
  }
}

class ImproveNotice extends ConsumerStatefulWidget {
  const ImproveNotice({super.key, required this.jobId, required this.offer, required this.onImprove});

  final String jobId;
  final ImproveOffer offer;
  final Future<bool> Function() onImprove;

  @override
  ConsumerState<ImproveNotice> createState() => _ImproveNoticeState();
}

class _ImproveNoticeState extends ConsumerState<ImproveNotice> {
  bool _hidden = false, _busy = false;

  @override
  Widget build(BuildContext context) {
    if (_hidden) return const SizedBox.shrink();
    final t = MacosTheme.of(context).typography;
    final o = widget.offer;
    final est = ref.watch(improveEstimateProvider(widget.jobId)).value?.estimate;
    final n = '${o.count} line${o.count == 1 ? '' : 's'}';
    return Padding(
      key: const Key('improve-offer'),
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '$n ${o.count == 1 ? 'was' : 'were'} written by a lower-grade model. Improve $n with ${modelName(o.model)}?'
            '${est == null || est.summary.isEmpty ? '' : ' ${est.summary[0].toUpperCase()}${est.summary.substring(1)}.'}',
            key: const Key('improve-text'),
            style: t.caption1,
          ),
          AppButton(
            key: const Key('improve-go'),
            controlSize: ControlSize.small,
            onPressed: _busy
                ? null
                : () async {
                    setState(() => _busy = true);
                    final ok = await widget.onImprove();
                    if (mounted) setState(() => _busy = false);
                    if (ok && mounted) setState(() => _hidden = true);
                  },
            child: Text('Improve $n'),
          ),
          TextBtn(key: const Key('improve-later'), label: 'Not now', onPressed: () => setState(() => _hidden = true)),
        ],
      ),
    );
  }
}

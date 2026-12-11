import 'dart:math';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../../../core/ui/tick_box.dart';
import '../../voices/voice_choice.dart';
import '../application/review_controller.dart';

/// What Ask Kodama is opened with from a seek-bar range or a line's Fix menu (video seconds).
class AskPrefill {
  const AskPrefill(this.text, this.from, this.to);

  final String text;
  final double from, to;
}

/// "From 0:13 to 0:16 (lines 3–5): " — what Ask Kodama starts with for a picked stretch (video times).
AskPrefill askPrefill(double from, double to, List<int> ids) {
  final what = ids.isEmpty ? '' : ids.length == 1 ? ' (line ${ids.first})' : ' (lines ${ids.first}–${ids.last})';
  final text = (to - from).abs() < 0.05 ? 'At ${clock(from)}$what: ' : 'From ${clock(from)} to ${clock(to)}$what: ';
  return AskPrefill(text, from < to ? from : to, from < to ? to : from);
}

/// Speaker names that are not a character's name ("Boy", "Girls", "Minor 2"): never used in the examples.
final _generic = RegExp(
    r'^(unknown|unnamed.*|minor.*|boys?|girls?|m[ae]n|wom[ae]n|kids?|child(ren)?|students?|crowd|everyone|all|'
    r'people|voices?|others?|narrator|announcer|commentators?|teachers?|guys?|old (man|woman)|young (man|woman))$',
    caseSensitive: false);

/// The Ask Kodama placeholder and example chips, built from this job's own characters and line times
/// (named speakers only, the ones with the most lines first). No language model.
class AskExamples {
  const AskExamples(this.placeholder, this.all);

  final String placeholder;

  /// Every example of this job (5); the tab shows 3 of them.
  final List<String> all;

  static final _rng = Random();
  static List<int>? _last;

  /// Three examples, a different set from the last time the tab opened.
  List<String> pick([Random? rng]) {
    final sets = <List<int>>[
      for (var a = 0; a < all.length; a++)
        for (var b = a + 1; b < all.length; b++)
          for (var c = b + 1; c < all.length; c++) [a, b, c],
    ];
    final last = _last;
    final options = sets.where((x) => last == null || x.join() != last.join()).toList();
    final chosen = options[(rng ?? _rng).nextInt(options.length)];
    _last = chosen;
    return [for (final i in chosen) all[i]];
  }

  factory AskExamples.of(ReviewState s) {
    final offset = s.media?.lineOffsetS ?? 0;
    final lines = [for (final l in s.lines.lines) s.view(l)];
    final count = <String, int>{};
    for (final l in lines) {
      final c = l.character?.trim() ?? '';
      if (c.isNotEmpty) count[c] = (count[c] ?? 0) + 1;
    }
    final named = count.keys.where((c) => !_generic.hasMatch(c)).toList()
      ..sort((x, y) => count[y]!.compareTo(count[x]!));
    final generic = count.keys.where((c) => _generic.hasMatch(c) && !c.toLowerCase().startsWith(RegExp('unknown|unnamed|minor'))).toList()
      ..sort((x, y) => count[y]!.compareTo(count[x]!));
    final a = named.isNotEmpty ? named.first : 'the ${generic.isNotEmpty ? generic.first.toLowerCase() : 'boy'}';
    final b = named.length > 1 ? named[1] : named.isNotEmpty ? named.first : null;
    String at(Iterable<ReviewLine> ls, double share) {
      final l = ls.toList();
      return l.isEmpty ? '0:30' : clock(l[(l.length * share).floor().clamp(0, l.length - 1)].start + offset);
    }

    final who = named.isNotEmpty ? named.first : generic.firstOrNull;  // the speaker of "<A> sounds too calm"
    final aLines = who == null ? lines : lines.where((l) => l.character?.trim().toLowerCase() == who.toLowerCase());
    final calm = '$a sounds too calm at ${at(aLines, 0.5)}';
    final name = b == null ? 'A name is wrong in the whole episode' : "$b's name is wrong in the whole episode";
    String cap(String x) => x[0].toUpperCase() + x.substring(1);
    return AskExamples(
      'e.g. $calm, or ${b == null ? 'a name is wrong in the whole episode' : name}',
      [
        cap(calm),
        name,
        'Give $a a younger voice',
        'Re-do everything after ${at(lines, 0.66)}',
        'Keep the original voice when several people shout',
      ],
    );
  }
}

/// The conversation of the Ask Kodama tab, kept by the panel while the user switches tabs.
class AskSession extends ChangeNotifier {
  final text = TextEditingController();
  List<double>? range;
  AskAnswer? answer;
  String? question, error;
  bool busy = false;
  final Set<int> off = {};
  bool added = false;

  void prefill(AskPrefill p) {
    text.text = p.text;
    text.selection = TextSelection.collapsed(offset: p.text.length);
    range = [p.from, p.to];
    answer = null;
    error = null;
    added = false;
    notifyListeners();
  }

  void changed() => notifyListeners();

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }
}

/// M7e part 2 "Ask Kodama": the user asks in their own words about the whole video and its series; Kodama (the
/// user's language models, only Kodama's fixed actions) answers with a proposal. Ticked changes are added to the
/// Fixes tab; nothing runs until Apply fixes. Replaces the old "Describe the problem" box.
class AskKodamaTab extends ConsumerStatefulWidget {
  const AskKodamaTab({super.key, required this.jobId, required this.state, required this.session, this.atS, this.onAdded});

  final String jobId;
  final ReviewState state;
  final AskSession session;

  /// The player position (video seconds).
  final double? Function()? atS;

  /// After Add: e.g. show the Fixes tab.
  final VoidCallback? onAdded;

  @override
  ConsumerState<AskKodamaTab> createState() => _AskKodamaTabState();
}

class _AskKodamaTabState extends ConsumerState<AskKodamaTab> {
  AskSession get s => widget.session;

  /// Built once per opening of the tab: a different set of example chips each time.
  late final AskExamples _examples = AskExamples.of(widget.state);
  late final List<String> _chips = _examples.pick();

  @override
  void initState() {
    super.initState();
    s.addListener(_changed);
  }

  void _useExample(String text) {
    s.text.text = text;
    s.text.selection = TextSelection.collapsed(offset: text.length);
    s.changed();
  }

  @override
  void didUpdateWidget(AskKodamaTab old) {
    super.didUpdateWidget(old);
    if (old.session != s) {
      old.session.removeListener(_changed);
      s.addListener(_changed);
    }
  }

  @override
  void dispose() {
    s.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _ask({bool allowLower = false}) async {
    final api = ref.read(engineApiProvider);
    final q = s.text.text.trim();
    if (api == null || q.isEmpty || s.busy) return;
    s
      ..busy = true
      ..error = null
      ..answer = null
      ..added = false
      ..question = q
      ..changed();
    try {
      final a = await api.ask(widget.jobId, q, range: s.range, atS: widget.atS?.call(), allowLower: allowLower);
      s
        ..answer = a
        ..off.clear();
    } on ApiError catch (e) {
      s.error = '${e.message} ${e.action}';
    } finally {
      s
        ..busy = false
        ..changed();
    }
  }

  List<AskItem> get _fixItems => [for (final p in s.answer?.proposal ?? const <AskItem>[]) if (p.type != 'voice') p];

  void _add() {
    final a = s.answer;
    if (a == null) return;
    final c = ref.read(reviewProvider(widget.jobId).notifier);
    final fixes = <int, LineFix>{};
    final names = <String, String?>{};
    for (final p in _fixItems) {
      if (s.off.contains(p.id)) continue;
      switch (p.type) {
        case 'lines':
          for (final l in p.lines) {
            fixes[l] = (fixes[l] ?? const LineFix()).merge(LineFix.fromChange(p.change));
          }
        case 'name' when p.name != null && p.say != null:
          names[p.name!] = p.say;
        case 'style' when p.style != null:
          c.addStyle(p.style!, p.lines);
      }
    }
    c.addFixes(fixes, names: names);
    s
      ..answer = null
      ..added = true
      ..text.clear()
      ..range = null
      ..changed();
    widget.onAdded?.call();
  }

  void _voice(AskItem p) {
    final series = widget.state.lines.seriesId;
    if (series == null || p.character == null) return;
    showVoiceChoice(context, seriesId: series, character: p.character!, jobId: widget.jobId, lineIds: p.lines);
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final dim = Brand.grey;
    final a = s.answer;
    final fixItems = _fixItems;
    final chosen = fixItems.where((p) => !s.off.contains(p.id)).length;
    return ListView(key: const Key('ask-kodama'), padding: const EdgeInsets.fromLTRB(4, 4, 4, 12), children: [
      Row(children: [
        const KodamaMark(size: 18),
        const SizedBox(width: 8),
        Expanded(child: Text('Ask Kodama', style: t.headline)),
      ]),
      const SizedBox(height: 4),
      Text('Ask for changes in your own words, about this episode or the whole series.',
          style: t.caption1.copyWith(color: dim)),
      const SizedBox(height: 8),
      if (s.range case final r?)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(children: [
            Flexible(
              child: Text(
                (r[1] - r[0]).abs() < 0.05 ? 'About ${clock(r[0])}' : 'About ${clock(r[0])}–${clock(r[1])}',
                key: const Key('ask-range'),
                style: t.caption1,
              ),
            ),
            IconBtn(
              key: const Key('ask-range-clear'),
              icon: CupertinoIcons.xmark,
              tooltip: 'Ask about the whole episode',
              controlSize: ControlSize.small,
              onPressed: () => s
                ..range = null
                ..changed(),
            ),
          ]),
        ),
      MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, 
        key: const Key('ask-field'),
        controller: s.text,
        maxLines: 4,
        minLines: 2,
        placeholder: _examples.placeholder,
        onSubmitted: (_) => _ask(),
      ),
      const SizedBox(height: 6),
      Wrap(key: const Key('ask-examples'), spacing: 4, runSpacing: 4, children: [
        for (final (i, e) in _chips.indexed)
          AppButton(
            key: Key('ask-example-$i'),
            controlSize: ControlSize.small,
            secondary: true,
            onPressed: () => _useExample(e),
            child: Text(e),
          ),
      ]),
      const SizedBox(height: 6),
      Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        AppButton(
          key: const Key('ask-go'),
          controlSize: ControlSize.regular,
          onPressed: s.busy ? null : _ask,
          child: Text(s.busy ? 'Thinking…' : 'Ask'),
        ),
        Text('Nothing changes until you add what you want.', style: t.caption1.copyWith(color: dim)),
      ]),
      if (s.error != null)
        Padding(padding: const EdgeInsets.only(top: 6), child: ErrorLine(s.error!, key: const Key('ask-error'))),
      if (s.added)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: OkLine('Added to Fixes. Nothing runs until you apply them.', key: const Key('ask-added')),
        ),
      if (a != null) ...[
        const SizedBox(height: 10),
        if (s.question != null)
          Text('You: ${s.question}', style: t.caption1.copyWith(color: dim), maxLines: 3, overflow: TextOverflow.ellipsis),
        if (a.reply.isNotEmpty)
          Padding(padding: const EdgeInsets.only(top: 4), child: Text(a.reply, key: const Key('ask-reply'), style: t.body)),
        if (a.bestUnavailable case final b?) ...[
          const SizedBox(height: 6),
          WarningLine('${modelName(b.best)} isn\'t answering right now.', key: const Key('ask-best-busy')),
          const SizedBox(height: 4),
          AppButton(
            key: const Key('ask-allow-lower'),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: s.busy ? null : () => _ask(allowLower: true),
            child: Text('Ask ${modelName(b.next.label)}${b.next.grade == null ? '' : ' (${gradeText(b.next.grade!)})'}'),
          ),
        ],
        if (a.bestBusy)
          WarningLine('The best language model isn\'t answering right now. Try again in a little while.',
              key: const Key('ask-best-busy')),
        if (a.refused case final r?)
          Container(
            key: const Key('ask-refused'),
            margin: const EdgeInsets.only(top: 6),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: CupertinoColors.systemGrey4),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(r.message, style: t.body),
              if (r.suggestion.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('What Kodama can do: ${r.suggestion}', key: const Key('ask-suggestion'), style: t.caption1),
                ),
            ]),
          ),
        if (a.proposal.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('Proposed changes', style: t.headline),
          const SizedBox(height: 4),
          for (final p in a.proposal)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: p.type == 'voice'
                  ? Row(children: [
                      Expanded(child: Text(p.label, key: Key('ask-item-${p.id}'), style: t.body)),
                      const SizedBox(width: 6),
                      AppButton(
                        key: Key('ask-voice-${p.id}'),
                        controlSize: ControlSize.regular,
                        secondary: true,
                        onPressed: widget.state.lines.seriesId == null ? null : () => _voice(p),
                        child: const Text('Choose a voice'),
                      ),
                    ])
                  : TickBox(
                      key: Key('ask-item-${p.id}'),
                      value: !s.off.contains(p.id),
                      onChanged: (v) => s
                        ..off.removeWhere((x) => v && x == p.id)
                        ..off.addAll([if (!v) p.id])
                        ..changed(),
                      label: Text(p.label, style: t.body),
                    ),
            ),
          if (a.estimate case final e? when fixItems.isNotEmpty)
            Text('Re-dub: ${e.summary}', key: const Key('ask-estimate'), style: t.caption1.copyWith(color: dim)),
        ],
        if (a.note.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(a.note, key: const Key('ask-note'), style: t.caption1.copyWith(color: dim)),
          ),
        if (fixItems.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 6, children: [
            AppButton(
              key: const Key('ask-add'),
              controlSize: ControlSize.regular,
              onPressed: chosen == 0 ? null : _add,
              child: Text('Add $chosen fix${chosen == 1 ? '' : 'es'}'),
            ),
            AppButton(
              key: const Key('ask-dismiss'),
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () => s
                ..answer = null
                ..changed(),
              child: const Text('Dismiss'),
            ),
          ]),
        ],
      ],
    ]);
  }
}

/// "Best quality" / "Good" / "Basic".
String gradeText(String g) => switch (g) {
      'best' => 'Best quality',
      'good' => 'Good',
      'basic' => 'Basic',
      _ => g,
    };

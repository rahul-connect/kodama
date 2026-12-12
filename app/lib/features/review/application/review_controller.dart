import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../queue/application/queue_controller.dart';

part 'review_controller.g.dart';

/// A fix the user made to one line, not yet sent: only the changed fields (the PATCH /lines words).
class LineFix {
  const LineFix({
    this.dubText,
    this.character,
    this.skip,
    this.emotion,
    this.newTake,
    this.strongerEmotion,
    this.emotionFrom,
    this.moreRoom,
    this.lowerOriginal,
    this.voiceBank,
    this.suggested,
  });

  /// The suggested fix this came from, by its button name ("Re-dub in Yujin's voice"); shown in the Fixes tab,
  /// saved with the review work, never sent in the PATCH.
  final String? suggested;

  final String? dubText, character, emotion;
  final bool? skip, newTake, strongerEmotion, moreRoom, lowerOriginal, voiceBank;
  final int? emotionFrom;

  bool get isEmpty =>
      dubText == null && character == null && skip == null && emotion == null && !hasTake;

  /// v1.0.5: only a new name: a label, saved without a re-dub (the voice comes from the line's own audio).
  bool get labelOnly => character != null && dubText == null && skip == null && emotion == null && !hasTake;

  bool get hasTake =>
      newTake != null ||
      strongerEmotion != null ||
      emotionFrom != null ||
      moreRoom != null ||
      lowerOriginal != null ||
      voiceBank != null;

  /// [o]'s fields win where set.
  LineFix merge(LineFix o) => LineFix(
        dubText: o.dubText ?? dubText,
        character: o.character ?? character,
        skip: o.skip ?? skip,
        emotion: o.emotion ?? emotion,
        newTake: o.newTake ?? newTake,
        strongerEmotion: o.strongerEmotion ?? strongerEmotion,
        emotionFrom: o.emotionFrom ?? emotionFrom,
        moreRoom: o.moreRoom ?? moreRoom,
        lowerOriginal: o.lowerOriginal ?? lowerOriginal,
        voiceBank: o.voiceBank ?? voiceBank,
        suggested: o.suggested ?? suggested,
      );

  /// Only the text / voice / keep-original part (the line editor's fields) replaced by [o]'s.
  LineFix withBasics(LineFix o) => LineFix(
        dubText: o.dubText,
        character: o.character,
        skip: o.skip,
        emotion: emotion,
        newTake: newTake,
        strongerEmotion: strongerEmotion,
        emotionFrom: emotionFrom,
        moreRoom: moreRoom,
        lowerOriginal: lowerOriginal,
        voiceBank: voiceBank,
        suggested: suggested,
      );

  factory LineFix.fromChange(Map<String, Object?> c) => LineFix(
        dubText: c['dub_text'] as String?,
        character: c['character'] as String?,
        skip: c['skip'] as bool?,
        emotion: c['emotion'] as String?,
        newTake: c['new_take'] as bool?,
        strongerEmotion: c['stronger_emotion'] as bool?,
        emotionFrom: c['emotion_from'] as int?,
        moreRoom: c['more_room'] as bool?,
        lowerOriginal: c['lower_original'] as bool?,
        voiceBank: c['voice_bank'] as bool?,
        suggested: c['suggested'] as String?,
      );

  Map<String, Object?> toJson(int id) => {
        'id': id,
        'dub_text': ?dubText,
        'character': ?character,
        'skip': ?skip,
        'emotion': ?emotion,
        'new_take': ?newTake,
        'stronger_emotion': ?strongerEmotion,
        'emotion_from': ?emotionFrom,
        'more_room': ?moreRoom,
        'lower_original': ?lowerOriginal,
        'voice_bank': ?voiceBank,
      };

  /// As saved in the engine's review work: the PATCH words + which suggested fix it came from.
  Map<String, Object?> toSaved() => {...toJson(0)..remove('id'), 'suggested': ?suggested};

  /// The take part as the line will get it.
  LineTake? take(LineTake? was) {
    if (!hasTake) return was;
    return LineTake(
      newTake: newTake ?? was?.newTake ?? false,
      strongerEmotion: strongerEmotion ?? was?.strongerEmotion ?? false,
      emotionFrom: emotionFrom ?? was?.emotionFrom,
      moreRoom: moreRoom ?? was?.moreRoom ?? false,
      lowerOriginal: lowerOriginal ?? was?.lowerOriginal ?? false,
      voiceBank: voiceBank ?? was?.voiceBank ?? false,
    );
  }
}

/// The local pending fixes at one moment (for Undo).
typedef FixSnapshot = (Map<int, LineFix>, Map<String, String?>);

class ReviewState {
  const ReviewState({
    required this.media,
    required this.lines,
    this.names = const [],
    this.fixes = const {},
    this.nameFixes = const {},
    this.onlyFlagged = false,
    this.showHints = false,
    this.estimate,
    this.applying = false,
    this.error,
    this.undo = const [],
    this.styleFix,
    this.styleLines = const [],
    this.clarity,
    this.drafts = const {},
    this.shortened = const {},
    this.runFixes = const {},
    this.runNames = const {},
    this.runIds = const {},
    this.queuedIds = const [],
    this.namesSaved = 0,
  });

  /// v1.0.8: name-only changes saved at once this visit (labels: nothing to re-dub), shown apart in the bottom bar.
  final int namesSaved;

  /// The re-dub running now: its fixes (as applied, with their labels), name fixes and lines. Those lines show
  /// "Re-dubbing…" and are locked until it finishes.
  final Map<int, LineFix> runFixes;
  final Map<String, String?> runNames;
  final Set<int> runIds;

  /// "Apply when this finishes": the next batch's lines (empty: none queued).
  final List<int> queuedIds;

  /// A line of the running re-dub: no new fix until it is done.
  bool locked(int id) => runIds.contains(id);

  /// Lines the clarity check found shortened too much (kept after the offer is dismissed), with any proposal.
  final Map<int, ClarityLine> shortened;

  /// A possible problem the user may want to fix: a failing check, a strong flag, or shortened too much.
  bool problem(ReviewLine l) => l.checks.isNotEmpty || l.flagged || shortened.containsKey(l.id);

  /// The ONE suggested fix of a line: the engine's, else the clarity check's rewrite.
  SuggestedFix? suggestion(ReviewLine l) {
    if (l.suggestedFix case final f? when f.label.isNotEmpty) return f;
    final p = shortened[l.id]?.proposal;
    return p == null ? null : SuggestedFix(kind: 'redub_new_text', label: 'Re-dub with new text', fields: {'dub_text': p});
  }

  /// Half-typed text in the line editor, saved in the engine (restored when Watch & review opens again).
  final Map<int, String> drafts;

  /// Older dubs: the clarity check run on opening (null: not run, dismissed, or nothing to offer).
  final ClarityCheck? clarity;

  /// M7e Ask Kodama: a new translation style for the series, saved at Apply; [styleLines] re-dub with it.
  final TranslationStyle? styleFix;
  final List<int> styleLines;

  /// `null` while the job has no video (e.g. it is being re-dubbed and was never finished).
  final MediaInfo? media;
  final LinesInfo lines;
  final List<NameInfo> names;

  /// Pending changes, collected here until "Apply fixes".
  final Map<int, LineFix> fixes;

  /// Name → how to say it (`null`: back to automatic).
  final Map<String, String?> nameFixes;
  final bool onlyFlagged;

  /// Minor hints are shown too (and count as flagged).
  final bool showHints;
  final RedubEstimate? estimate;
  final bool applying;
  final ApiError? error;

  /// Earlier states of the pending fixes, newest last.
  final List<FixSnapshot> undo;

  bool isFlagged(ReviewLine l) => l.flagged || (showHints && l.hints.isNotEmpty);

  /// v1.0.8 "AI suggests checking (n)": lines with a possible problem (failing checks, a strong flag, shortened too
  /// much), always counted, whether or not the hints setting is on.
  int get problemCount => lines.lines.where(problem).length;
  int get flaggedCount => lines.lines.where(isFlagged).length;
  int get hintCount => lines.lines.where((l) => l.hints.isNotEmpty).length;
  List<ReviewLine> get shown => onlyFlagged ? lines.lines.where(isFlagged).toList() : lines.lines;

  /// Lines the next re-dub regenerates: fixed here, saved earlier but not re-dubbed, or using a renamed name.
  List<int> get redubIds {
    final ids = <int>{
      for (final e in fixes.entries)
        if (!e.value.labelOnly) e.key,
      ...lines.lines.where((l) => l.pending && !runIds.contains(l.id)).map((l) => l.id),
      for (final n in names.where((n) => nameFixes.containsKey(n.name))) ...n.lines,
      if (styleFix != null) ...styleLines,
    };
    return ids.toList()..sort();
  }

  int get pendingCount => fixes.length + nameFixes.length + (styleFix == null ? 0 : 1) +
      lines.lines.where((l) => l.pending && !fixes.containsKey(l.id) && !runIds.contains(l.id)).length;

  /// The line as the user will get it (with the local fix applied).
  ReviewLine view(ReviewLine l) {
    final f = fixes[l.id];
    if (f == null) return l;
    return ReviewLine(
      id: l.id,
      start: l.start,
      end: l.end,
      subText: l.subText,
      dubText: f.dubText ?? l.dubText,
      character: f.character ?? l.character,
      emotion: f.emotion ?? l.emotion,
      skip: f.skip ?? l.skip,
      flags: l.flags,
      hints: l.hints,
      warnings: l.warnings,
      heard: l.heard,
      pending: true,
      take: f.take(l.take),
      versions: l.versions,
      failed: l.failed,
      scriptGrade: l.scriptGrade,
      lowerGrade: l.lowerGrade,
      checks: l.checks,
      suggestedFix: l.suggestedFix,
      retakes: l.retakes,
      label: f.character ?? l.label,
      voiceRef: l.voiceRef,
      revoice: l.revoice,
    );
  }

  ReviewState copyWith({
    MediaInfo? media,
    LinesInfo? lines,
    List<NameInfo>? names,
    Map<int, LineFix>? fixes,
    Map<String, String?>? nameFixes,
    bool? onlyFlagged,
    bool? showHints,
    RedubEstimate? estimate,
    bool clearEstimate = false,
    bool? applying,
    ApiError? error,
    bool clearError = false,
    List<FixSnapshot>? undo,
    TranslationStyle? styleFix,
    List<int>? styleLines,
    bool clearStyle = false,
    ClarityCheck? clarity,
    bool clearClarity = false,
    Map<int, String>? drafts,
    Map<int, ClarityLine>? shortened,
    Map<int, LineFix>? runFixes,
    Map<String, String?>? runNames,
    Set<int>? runIds,
    List<int>? queuedIds,
    int? namesSaved,
  }) =>
      ReviewState(
        media: media ?? this.media,
        lines: lines ?? this.lines,
        names: names ?? this.names,
        fixes: fixes ?? this.fixes,
        nameFixes: nameFixes ?? this.nameFixes,
        onlyFlagged: onlyFlagged ?? this.onlyFlagged,
        showHints: showHints ?? this.showHints,
        estimate: clearEstimate ? null : (estimate ?? this.estimate),
        applying: applying ?? this.applying,
        error: clearError ? null : (error ?? this.error),
        undo: undo ?? this.undo,
        styleFix: clearStyle ? null : (styleFix ?? this.styleFix),
        styleLines: clearStyle ? const [] : (styleLines ?? this.styleLines),
        clarity: clearClarity ? null : (clarity ?? this.clarity),
        drafts: drafts ?? this.drafts,
        shortened: shortened ?? this.shortened,
        runFixes: runFixes ?? this.runFixes,
        runNames: runNames ?? this.runNames,
        runIds: runIds ?? this.runIds,
        queuedIds: queuedIds ?? this.queuedIds,
        namesSaved: namesSaved ?? this.namesSaved,
      );

  /// Lines (by id) whose time span touches [fromS, toS] (line times, not video times); a click (from == to)
  /// takes the line playing then, else the nearest one within a second.
  List<int> linesIn(double fromS, double toS) {
    final a = fromS < toS ? fromS : toS, b = fromS < toS ? toS : fromS;
    final hit = [for (final l in lines.lines) if (l.end >= a && l.start <= b) l.id];
    if (hit.isNotEmpty || b - a > 0.05) return hit;
    ReviewLine? best;
    var d = 1.0;
    for (final l in lines.lines) {
      final x = a < l.start ? l.start - a : a - l.end;
      if (x <= d) (best, d) = (l, x);
    }
    return best == null ? const [] : [best.id];
  }
}

/// The review screen of one job: video info, lines, names, the pending fixes and "Apply fixes"
/// (one re-dub of only those lines in one GPU run).
@riverpod
class Review extends _$Review {
  int _estimateRun = 0;

  @override
  Future<ReviewState> build(String jobId) async {
    final api = ref.watch(engineApiProvider);
    if (api == null) throw const ApiError('engine_down', 'The engine is not running.', 'Wait a moment, or restart it in Settings.');
    final (media, lines, names) = await (api.media(jobId), api.lines(jobId), api.names(jobId)).wait;
    // the work saved in the engine: fixes waiting, drafts, the dismissed offer (nothing is kept in app memory)
    var work = const ReviewWork();
    try {
      work = await api.reviewWork(jobId);
    } on ApiError {
      // an older engine: start empty
    }
    final ids = {for (final l in lines.lines) l.id};
    final fixes = <int, LineFix>{
      for (final e in work.fixes.entries)
        if (ids.contains(e.key) && !LineFix.fromChange(e.value).isEmpty) e.key: _upgraded(LineFix.fromChange(e.value)),
    };
    final nameFixes = {
      for (final e in work.names.entries)
        if (names.any((n) => n.name == e.key)) e.key: e.value,
    };
    _clarityDone = work.clarityDismissed;
    final s = ReviewState(
        media: media,
        lines: lines,
        names: names,
        fixes: fixes,
        nameFixes: nameFixes,
        drafts: {for (final e in work.drafts.entries) if (ids.contains(e.key)) e.key: e.value},
        runFixes: {for (final e in work.running.entries) e.key: LineFix.fromChange(e.value)},
        runNames: work.runningNames,
        runIds: {...work.runningIds, ...work.running.keys},
        queuedIds: work.queued);
    listenSelf((prev, next) {
      final p = prev?.value, n = next.value;
      if (p != null && n != null && (!identical(p.fixes, n.fixes) || !identical(p.nameFixes, n.nameFixes))) _saveFixes(n);
    });
    if (s.redubIds.isNotEmpty) unawaited(Future.microtask(_estimate));
    if (lines.dubbed && !_clarityDismissed) unawaited(Future.microtask(_checkClarity));
    return s;
  }

  bool _clarityDone = false;

  /// v1.0.8: a waiting "Wrong voice → name" saved by 1.0.5–1.0.7 as a name only becomes "Re-dub in the name's voice"
  /// (name-only changes are saved at once now, so a waiting one is always such a pick).
  static LineFix _upgraded(LineFix f) => f.labelOnly ? f.merge(const LineFix(voiceBank: true)) : f;
  Future<void> _saving = Future.value();

  /// Saves go out one after another (the latest wins); a failed save is tried again with the next change.
  void _save(Map<String, Object?> work) {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    _saving = _saving.then((_) async {
      try {
        await api.saveReviewWork(jobId, work);
        if (work.containsKey('fixes')) unawaited(ref.read(queueProvider.notifier).refresh()); // "n fixes waiting"
      } on ApiError {
        // kept on screen; the next change saves everything again
      }
    });
  }

  void _saveFixes(ReviewState s) => _save({
        'fixes': {for (final e in s.fixes.entries) '${e.key}': e.value.toSaved()},
        'names': {for (final e in s.nameFixes.entries) e.key: e.value},
      });

  /// The line editor's half-typed text (the editor calls this ~1 s after typing stops; null: none any more).
  void saveDraft(int id, String? text) {
    final s = _s;
    if (s == null || (text == null && !s.drafts.containsKey(id)) || s.drafts[id] == text) return;
    final drafts = {...s.drafts}..remove(id);
    if (text != null) drafts[id] = text;
    state = AsyncData(s.copyWith(drafts: drafts));
    _save({'drafts': {for (final e in drafts.entries) '${e.key}': e.value}});
  }

  /// Saved before the engine kept it (one app setting per job).
  String get _clarityKey => 'clarity_dismissed_$jobId';
  bool get _clarityDismissed => _clarityDone || (ref.read(sharedPrefsProvider).getBool(_clarityKey) ?? false);

  /// Older dubs: lines over-shortened by an earlier script → "n lines were shortened too much. Rewrite them?"
  /// (one batched language-model request in the engine, no GPU; nothing saved).
  Future<void> _checkClarity() async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      final c = await api.clarity(jobId);
      final s = _s;
      if (s != null && c.lines.isNotEmpty && !_clarityDismissed) {
        state = AsyncData(s.copyWith(
            clarity: c.proposals.isEmpty ? null : c, shortened: {for (final l in c.lines) l.id: l}));
      }
    } on ApiError {
      // only an offer: no language model now means no offer
    }
  }

  /// "Rewrite": the proposals become pending fixes (nothing runs until Apply fixes); the offer is not shown again.
  void rewriteShortened() {
    final c = _s?.clarity;
    if (c == null) return;
    addFixes({for (final l in c.proposals) l.id: LineFix(dubText: l.proposal)});
    dismissClarity();
  }

  void dismissClarity() {
    _clarityDone = true;
    _save({'clarity_dismissed': true});
    final s = _s;
    if (s != null) state = AsyncData(s.copyWith(clearClarity: true));
  }

  /// The Fixes tab's ✕: drop this line's pending fix (one Undo step).
  void removeFix(int id) {
    final s = _s;
    if (s == null || !s.fixes.containsKey(id)) return;
    state = AsyncData(s.copyWith(fixes: {...s.fixes}..remove(id), clearError: true, undo: _pushed(s)));
    _estimate();
  }

  ReviewState? get _s => state.value;

  void setOnlyFlagged(bool v) {
    final s = _s;
    if (s != null) state = AsyncData(s.copyWith(onlyFlagged: v));
  }

  void setShowHints(bool v) {
    final s = _s;
    if (s != null) state = AsyncData(s.copyWith(showHints: v));
  }

  List<FixSnapshot> _pushed(ReviewState s) {
    final u = [...s.undo, (s.fixes, s.nameFixes)];
    return u.length > 50 ? u.sublist(u.length - 50) : u;
  }

  /// Save a fix for a line; fields equal to the line as it is are dropped (so undoing an edit clears it).
  /// Take fixes made from the timeline stay.
  void fix(int id, {String? dubText, String? character, bool? skip}) {
    final s = _s;
    if (s == null) return;
    if (s.locked(id)) return; // being re-dubbed now
    final l = s.lines.lines.firstWhere((x) => x.id == id);
    final basics = LineFix(
      dubText: dubText == null || dubText.trim() == l.dubText ? null : dubText.trim(),
      character: character == null || character == l.character ? null : character,
      skip: skip == null || skip == l.skip ? null : skip,
    );
    final f = (s.fixes[id] ?? const LineFix()).withBasics(basics);
    final fixes = {...s.fixes}..remove(id);
    if (!f.isEmpty) fixes[id] = f;
    state = AsyncData(s.copyWith(fixes: fixes, clearError: true, undo: _pushed(s)));
    _estimate();
  }

  /// Add [add] to each line's pending fix (one Undo step for all of them).
  void addFixes(Map<int, LineFix> add, {Map<String, String?> names = const {}}) {
    final s = _s;
    if (s == null || (add.isEmpty && names.isEmpty)) return;
    final fixes = {...s.fixes};
    for (final e in add.entries) {
      final l = s.lines.lines.where((x) => x.id == e.key).firstOrNull;
      if (l == null || s.locked(e.key)) continue; // a line being re-dubbed now stays as it is
      var f = (fixes[e.key] ?? const LineFix()).merge(e.value);
      // drop what is the line already
      f = LineFix(
        dubText: f.dubText == null || f.dubText!.trim() == l.dubText ? null : f.dubText!.trim(),
        character: f.character == l.character ? null : f.character,
        skip: f.skip == l.skip ? null : f.skip,
        emotion: f.emotion == l.emotion ? null : f.emotion,
        newTake: f.newTake,
        strongerEmotion: f.strongerEmotion,
        emotionFrom: f.emotionFrom,
        moreRoom: f.moreRoom,
        lowerOriginal: f.lowerOriginal,
        voiceBank: f.voiceBank,
        suggested: f.suggested,
      );
      if (f.isEmpty) {
        fixes.remove(e.key);
      } else {
        fixes[e.key] = f;
      }
    }
    final nameFixes = {...s.nameFixes};
    for (final e in names.entries) {
      final n = s.names.where((x) => x.name == e.key).firstOrNull;
      if (n != null && e.value != null && e.value!.trim().isNotEmpty && e.value!.trim() != n.say) {
        nameFixes[e.key] = e.value!.trim();
      }
    }
    // v1.0.8: a new name alone is a label: saved at once, nothing waits for a re-dub
    final labels = {
      for (final id in add.keys)
        if (fixes[id] case final f? when f.labelOnly) id: f,
    };
    fixes.removeWhere((id, _) => labels.containsKey(id));
    state = AsyncData(s.copyWith(fixes: fixes, nameFixes: nameFixes, clearError: true, undo: _pushed(s)));
    _estimate();
    if (labels.isNotEmpty) unawaited(_saveLabels(labels));
  }

  Future<void> _saveLabels(Map<int, LineFix> labels) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    final ids = labels.keys.toList()..sort();
    try {
      final lines = await api.patchLines(jobId, [for (final id in ids) labels[id]!.toJson(id)]);
      final s = _s;
      if (s != null) state = AsyncData(s.copyWith(lines: lines, namesSaved: s.namesSaved + ids.length));
    } on ApiError catch (e) {
      final s = _s;
      if (s != null) state = AsyncData(s.copyWith(error: e));
    }
  }

  /// A timeline quick fix on [ids]. Wrong voice: [character]; wrong words / too fast: [texts] per line;
  /// wrong emotion: a new take with a stronger emotion reference, optionally like line [emotionFrom].
  void quick(String kind, List<int> ids, {String? character, Map<int, String>? texts, int? emotionFrom, String? emotion}) {
    final f = switch (kind) {
      // v1.0.8: picking a character re-dubs the line in that character's voice (Rename stays a label)
      'wrong_voice' => {for (final id in ids) id: LineFix(character: character, voiceBank: true)},
      'wrong_words' || 'too_fast' => {for (final e in (texts ?? const <int, String>{}).entries) e.key: LineFix(dubText: e.value)},
      'cut_off' => {for (final id in ids) id: const LineFix(moreRoom: true, newTake: true)},
      'wrong_emotion' => {
          for (final id in ids)
            id: LineFix(newTake: true, strongerEmotion: true, emotionFrom: emotionFrom == id ? null : emotionFrom,
                emotion: emotion == null || emotion.trim().isEmpty ? null : emotion.trim()),
        },
      'keep_original' => {for (final id in ids) id: const LineFix(skip: true)},
      _ => const <int, LineFix>{},
    };
    addFixes(f);
  }

  /// Back to the pending fixes as they were before the last change.
  /// Fix → Wrong voice → "Rename character": series-wide (every episode shows the new name, the voice stays, nothing
  /// is re-dubbed). Returns the engine's error, or null.
  Future<ApiError?> renameCharacter(String from, String to) async {
    final s = _s, api = ref.read(engineApiProvider), series = s?.lines.seriesId;
    final name = to.trim();
    if (s == null || api == null || series == null || name.isEmpty || name == from) return null;
    try {
      await api.patchVoices(series, {
        'rename': {'from': from, 'to': name, 'create': true},
      });
      final lines = await api.lines(jobId);
      state = AsyncData((_s ?? s).copyWith(lines: lines));
      return null;
    } on ApiError catch (e) {
      return e;
    }
  }

  void undo() {
    final s = _s;
    if (s == null || s.undo.isEmpty) return;
    final (fixes, names) = s.undo.last;
    state = AsyncData(s.copyWith(fixes: fixes, nameFixes: names, undo: s.undo.sublist(0, s.undo.length - 1), clearError: true));
    _estimate();
  }

  /// An earlier version's settings become the line's pending fix (saved in the engine).
  Future<void> revert(int lineId, int version) async {
    final s = _s, api = ref.read(engineApiProvider);
    if (s == null || api == null) return;
    try {
      final lines = await api.revertLine(jobId, lineId, version);
      final fixes = {...(_s ?? s).fixes}..remove(lineId);
      state = AsyncData((_s ?? s).copyWith(lines: lines, fixes: fixes, clearError: true));
      _estimate();
    } on ApiError catch (e) {
      state = AsyncData((_s ?? s).copyWith(error: e));
    }
  }

  /// How to say a name for the whole series; `null` = back to automatic.
  void setName(String name, String? say) {
    final s = _s;
    if (s == null) return;
    final n = s.names.firstWhere((x) => x.name == name);
    final t = say?.trim();
    final m = {...s.nameFixes}..remove(name);
    if (t == null ? n.setByYou : (t.isNotEmpty && t != n.say)) m[name] = t;
    state = AsyncData(s.copyWith(nameFixes: m, clearError: true, undo: _pushed(s)));
    _estimate();
  }

  void discard() {
    final s = _s;
    if (s == null) return;
    state = AsyncData(s.copyWith(fixes: const {}, nameFixes: const {}, clearEstimate: true, clearError: true, undo: _pushed(s)));
    _estimate();
  }

  bool _warmed = false;

  /// Settings → "Get the GPU ready when I add the first fix": once per review, a Colab job only.
  Future<void> _warmUp() async {
    final s = _s, api = ref.read(engineApiProvider);
    if (_warmed || s == null || api == null || s.redubIds.isEmpty) return;
    final job = ref.read(queueProvider).jobs.where((v) => v.job.id == jobId).firstOrNull?.job;
    if (job?.gpuProvider != 'colab') return;
    _warmed = true;
    try {
      if ((await api.gpuSettings()).warmupOnFix) await api.warmup();
    } on ApiError {
      // only a head start: the re-dub sets the GPU up itself
    }
  }

  Future<void> _estimate() async {
    unawaited(_warmUp());
    final run = ++_estimateRun;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final s = _s, api = ref.read(engineApiProvider);
    if (run != _estimateRun || s == null || api == null) return;
    final ids = s.redubIds;
    if (ids.isEmpty) {
      state = AsyncData(s.copyWith(clearEstimate: true));
      return;
    }
    try {
      final e = await api.redubEstimate(jobId, ids);
      if (run == _estimateRun && _s != null) state = AsyncData(_s!.copyWith(estimate: e));
    } on ApiError {
      // no estimate: the button still works
    }
  }

  /// M7e "Improve n lines": re-dub only the lines a lower-grade model wrote, with the best model that answers now.
  /// v1.0.5 "Re-voice with original voices": re-dub the lines whose voice came from a name.
  Future<bool> revoice() async {
    final s = _s, api = ref.read(engineApiProvider);
    if (s == null || api == null) return false;
    try {
      final job = await api.revoice(jobId);
      ref.read(queueProvider.notifier).put(job);
      state = AsyncData(s.copyWith(lines: await api.lines(jobId)));
      return true;
    } on ApiError catch (e) {
      state = AsyncData((_s ?? s).copyWith(error: e));
      return false;
    }
  }

  Future<bool> improve() async {
    final s = _s, api = ref.read(engineApiProvider);
    if (s == null || api == null) return false;
    try {
      final job = await api.improve(jobId);
      ref.read(queueProvider.notifier).put(job);
      state = AsyncData(s.copyWith(lines: await api.lines(jobId)));
      return true;
    } on ApiError catch (e) {
      state = AsyncData((_s ?? s).copyWith(error: e));
      return false;
    }
  }

  /// M7e Ask Kodama: a translation style for the series as a pending fix (saved at Apply, never before).
  void addStyle(TranslationStyle style, List<int> lines) {
    final s = _s;
    if (s == null) return;
    state = AsyncData(s.copyWith(styleFix: style, styleLines: lines, clearError: true));
    _estimate();
  }

  void dropStyle() {
    final s = _s;
    if (s == null) return;
    state = AsyncData(s.copyWith(clearStyle: true));
    _estimate();
  }

  /// Send the fixes and start one re-dub of only the affected lines. [after]: a re-dub of fixes is running —
  /// "Apply when this finishes" queues them (the engine applies the saved fixes and starts it by itself; they stay
  /// editable until then).
  Future<bool> apply({bool after = false}) async {
    final s = _s, api = ref.read(engineApiProvider);
    if (s == null || api == null) return false;
    if (after) {
      if (s.redubIds.isEmpty) return false;
      state = AsyncData(s.copyWith(applying: true, clearError: true));
      try {
        final job = await api.redub(jobId, s.redubIds, after: true);
        ref.read(queueProvider.notifier).put(job);
        state = AsyncData((_s ?? s).copyWith(applying: false, queuedIds: s.redubIds));
        return true;
      } on ApiError catch (e) {
        state = AsyncData((_s ?? s).copyWith(applying: false, error: e));
        return false;
      }
    }
    if (s.redubIds.isEmpty && s.fixes.isNotEmpty && s.styleFix == null && s.nameFixes.isEmpty) {
      // v1.0.5: only new names (labels): saved, nothing to re-dub
      try {
        final ids = s.fixes.keys.toList()..sort();
        final lines = await api.patchLines(jobId, [for (final id in ids) s.fixes[id]!.toJson(id)]);
        state = AsyncData(s.copyWith(lines: lines, fixes: const {}, undo: const [], clearEstimate: true, drafts: const {}));
        _save({'drafts': const <String, Object?>{}});
        return true;
      } on ApiError catch (e) {
        state = AsyncData(s.copyWith(error: e));
        return false;
      }
    }
    if (s.redubIds.isEmpty) {
      // only a style change that alters no line of this episode: save it, nothing to re-dub
      if (s.styleFix == null || s.lines.seriesId == null) return false;
      try {
        await api.setSeriesStyle(s.lines.seriesId!, s.styleFix!);
        state = AsyncData(s.copyWith(clearStyle: true, clearEstimate: true));
        return true;
      } on ApiError catch (e) {
        state = AsyncData(s.copyWith(error: e));
        return false;
      }
    }
    state = AsyncData(s.copyWith(applying: true, clearError: true));
    try {
      final ids = s.redubIds;
      var lines = s.lines;
      if (s.fixes.isNotEmpty) {
        final ids = s.fixes.keys.toList()..sort();
        lines = await api.patchLines(jobId, [for (final id in ids) s.fixes[id]!.toJson(id)]);
      }
      var names = s.names;
      if (s.nameFixes.isNotEmpty) names = await api.setNames(jobId, s.nameFixes);
      if (s.styleFix case final st? when s.lines.seriesId != null) await api.setSeriesStyle(s.lines.seriesId!, st);
      final job = await api.redub(jobId, ids);
      ref.read(queueProvider.notifier).put(job);
      state = AsyncData(s.copyWith(
          lines: lines, names: names, fixes: const {}, nameFixes: const {}, applying: false, clearEstimate: true,
          undo: const [], clearStyle: true, drafts: const {},
          runFixes: s.fixes, runNames: s.nameFixes, runIds: {...ids}, queuedIds: const []));
      _save({'drafts': const <String, Object?>{}});  // the engine cleared the fixes with the re-dub
      return true;
    } on ApiError catch (e) {
      // what was saved stays saved in the engine (shown as pending after a reload)
      state = AsyncData((_s ?? s).copyWith(applying: false, error: e));
      return false;
    }
  }
}

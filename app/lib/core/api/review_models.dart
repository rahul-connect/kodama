// M5 player + review: the shapes of /media, /lines, /names and the re-dub estimate (docs/API.md).
import 'm7e_models.dart' show ImproveOffer;

/// `GET /v1/jobs/{id}/media`.
class MediaInfo {
  const MediaInfo({
    required this.file,
    this.durationS,
    this.lineOffsetS = 0,
    this.partial = false,
    this.dubEndS,
    this.chapters = const [],
    this.audio = const [],
    this.subtitles = const [],
  });

  final String file;
  final double? durationS;

  /// Add to a line's start/end to get the time in this video.
  final double lineOffsetS;
  final bool partial;

  /// Partial dub: where the dubbed part ends (video time).
  final double? dubEndS;
  final List<Chapter> chapters;
  final List<MediaTrack> audio;
  final List<MediaTrack> subtitles;

  /// The first audio track that is not the dub (the original voices).
  MediaTrack? get originalAudio =>
      audio.where((t) => !t.dub && t.language == 'jpn').firstOrNull ?? audio.where((t) => !t.dub).firstOrNull;
  MediaTrack? get dubAudio => audio.where((t) => t.dub).firstOrNull;

  factory MediaInfo.fromJson(Map<String, dynamic> j) => MediaInfo(
        file: j['file'] as String,
        durationS: (j['duration_s'] as num?)?.toDouble(),
        lineOffsetS: (j['line_offset_s'] as num?)?.toDouble() ?? 0,
        partial: j['partial'] as bool? ?? false,
        dubEndS: (j['dub_end_s'] as num?)?.toDouble(),
        chapters: [for (final c in (j['chapters'] as List?) ?? const []) Chapter.fromJson((c as Map).cast())],
        audio: [for (final t in (j['audio'] as List?) ?? const []) MediaTrack.fromJson((t as Map).cast())],
        subtitles: [for (final t in (j['subtitles'] as List?) ?? const []) MediaTrack.fromJson((t as Map).cast())],
      );
}

class Chapter {
  const Chapter(this.title, this.startS, this.endS);

  final String title;
  final double startS, endS;

  factory Chapter.fromJson(Map<String, dynamic> j) =>
      Chapter(j['title'] as String? ?? '', (j['start_s'] as num).toDouble(), (j['end_s'] as num).toDouble());
}

class MediaTrack {
  const MediaTrack({required this.index, this.language, this.title, this.isDefault = false, this.dub = false});

  /// The n-th track of its kind, in file order.
  final int index;
  final String? language;
  final String? title;
  final bool isDefault;
  final bool dub;

  /// "English (AI dub)", "Japanese", else the language, else "Track 2".
  String get label {
    if ((title ?? '').isNotEmpty) return title!;
    return switch (language) {
      'jpn' => 'Japanese',
      'eng' => 'English',
      null || '' || 'und' => 'Track ${index + 1}',
      final l => l,
    };
  }

  factory MediaTrack.fromJson(Map<String, dynamic> j) => MediaTrack(
        index: j['index'] as int,
        language: j['language'] as String?,
        title: j['title'] as String?,
        isDefault: j['default'] as bool? ?? false,
        dub: j['dub'] as bool? ?? false,
      );
}

/// One line of `GET /v1/jobs/{id}/lines`.
class ReviewLine {
  const ReviewLine({
    required this.id,
    required this.start,
    required this.end,
    required this.subText,
    required this.dubText,
    this.character,
    this.emotion,
    this.skip = false,
    this.flags = const [],
    this.hints = const [],
    this.warnings = const [],
    this.heard,
    this.pending = false,
    this.take,
    this.versions = 0,
    this.failed = false,
    this.scriptGrade,
    this.lowerGrade = false,
    this.checks = const [],
    this.suggestedFix,
    this.retakes = 0,
    this.label,
    this.voiceRef,
    this.revoice = false,
  });

  /// v1.0.5: the name to show ("Voice 2" when the speaker is not known for sure); names are labels, not voices.
  final String? label;

  /// Where the voice came from: `own` · `nearby` · `character` · `chosen` (null before the GPU run).
  final String? voiceRef;

  /// Dubbed before v1.0.5 with a voice chosen by its speaker name ("Re-voice with original voices").
  final bool revoice;

  /// What the name column shows.
  String get who => label ?? character ?? 'Unknown';

  /// Dub quality: the checks the line still fails after the GPU run (`no_voice`, `wrong_words`, `length`, `timing`,
  /// `too_long`, `too_short`, `japanese_left`, `shortened`, `name_lost`, `question_lost`).
  final List<String> checks;

  /// The engine's ONE suggested fix for what still fails (null: none).
  final SuggestedFix? suggestedFix;

  /// Automatic retakes the GPU made for this line.
  final int retakes;

  /// Re-dubbed (or reverted) at least once: earlier versions are kept.
  bool get fixed => versions > 0;

  /// M7e: the grade of the model that wrote this line's script; [lowerGrade] when below the best one set up.
  final String? scriptGrade;
  final bool lowerGrade;

  /// M8b: the GPU could not dub this line (after a retry); it keeps the original audio ("Couldn't dub this line").
  final bool failed;

  final int id;
  final double start, end;
  final String subText, dubText;
  final String? character, emotion;
  final bool skip;
  /// Strong problems (shown by default).
  final List<String> flags;

  /// Minor hints (behind "Show minor hints").
  final List<String> hints;
  final List<String> warnings;
  final String? heard;

  /// Fixed but not re-dubbed yet (saved in the engine).
  final bool pending;

  /// The line's take fixes (new seed, stronger emotion, another emotion clip, more room), if any.
  final LineTake? take;

  /// How many earlier versions the engine keeps (`/lines/{line}/versions`).
  final int versions;

  bool get flagged => flags.isNotEmpty;

  factory ReviewLine.fromJson(Map<String, dynamic> j) => ReviewLine(
        id: j['id'] as int,
        start: (j['start'] as num).toDouble(),
        end: (j['end'] as num).toDouble(),
        subText: j['sub_text'] as String? ?? '',
        dubText: j['dub_text'] as String? ?? '',
        character: j['character'] as String?,
        emotion: j['emotion'] as String?,
        skip: j['skip'] as bool? ?? false,
        flags: [for (final f in (j['flags'] as List?) ?? const []) f as String],
        hints: [for (final f in (j['hints'] as List?) ?? const []) f as String],
        warnings: [for (final w in (j['warnings'] as List?) ?? const []) w as String],
        heard: j['heard'] as String?,
        pending: j['pending'] as bool? ?? false,
        take: j['take'] is Map ? LineTake.fromJson((j['take'] as Map).cast()) : null,
        versions: j['versions'] as int? ?? 0,
        failed: j['failed'] as bool? ?? false,
        scriptGrade: j['script_grade'] as String?,
        lowerGrade: j['lower_grade'] as bool? ?? false,
        checks: [for (final c in (j['checks'] as List?) ?? const []) c as String],
        suggestedFix: j['suggested_fix'] is Map ? SuggestedFix.fromJson((j['suggested_fix'] as Map).cast()) : null,
        retakes: j['retakes'] as int? ?? 0,
        label: j['label'] as String?,
        voiceRef: j['voice_ref'] as String?,
        revoice: j['revoice'] as bool? ?? false,
      );
}

/// v1.0.5 `GET /v1/jobs/{id}/revoice`: lines of an older dub whose voice was chosen by a name, and the estimate.
class RevoiceOffer {
  const RevoiceOffer({required this.count, this.lineIds = const [], this.estimate});

  final int count;
  final List<int> lineIds;
  final RedubEstimate? estimate;

  factory RevoiceOffer.fromJson(Map<String, dynamic> j) => RevoiceOffer(
        count: j['count'] as int? ?? 0,
        lineIds: [for (final i in (j['line_ids'] as List?) ?? const []) i as int],
        estimate: j['estimate'] is Map ? RedubEstimate.fromJson((j['estimate'] as Map).cast()) : null,
      );
}

/// `suggested_fix` of a line: one fix the re-dub flow runs (PATCH [fields], then re-dub).
class SuggestedFix {
  const SuggestedFix({required this.kind, required this.label, this.fields = const {}, this.reason});

  /// redub_more_time | redub_new_text | redub_voice | redub_emotion | lower_original | keep_original
  final String kind;
  final String label;
  final Map<String, Object?> fields;

  /// Why "Keep the original" is the best fix here (shown under the button), else null.
  final String? reason;

  /// The Fix menu's quick fix that does the same (preselected), or null.
  String? get quickKind => switch (kind) {
        'redub_more_time' => 'cut_off',
        'redub_new_text' => 'wrong_words',
        'redub_voice' => 'wrong_voice',
        'redub_emotion' => 'wrong_emotion',
        'keep_original' => 'keep_original',
        _ => null,
      };

  factory SuggestedFix.fromJson(Map<String, dynamic> j) => SuggestedFix(
        kind: j['kind'] as String? ?? '',
        label: j['label'] as String? ?? '',
        fields: ((j['fields'] as Map?) ?? const {}).cast<String, Object?>(),
        reason: j['reason'] as String?,
      );
}

/// `POST /v1/jobs/{id}/clarity`: lines whose dub lost meaning, a name or the question, with proposed rewrites.
class ClarityCheck {
  const ClarityCheck({this.checked = 0, this.lines = const []});

  final int checked;
  final List<ClarityLine> lines;

  /// Lines with a proposal (what "Rewrite them?" adds to Fixes).
  List<ClarityLine> get proposals => [for (final l in lines) if (l.proposal != null) l];

  factory ClarityCheck.fromJson(Map<String, dynamic> j) => ClarityCheck(
        checked: j['checked'] as int? ?? 0,
        lines: [for (final l in (j['lines'] as List?) ?? const []) ClarityLine.fromJson((l as Map).cast())],
      );
}

class ClarityLine {
  const ClarityLine({required this.id, this.problems = const [], this.proposal});

  final int id;
  final List<String> problems;
  final String? proposal;

  factory ClarityLine.fromJson(Map<String, dynamic> j) => ClarityLine(
        id: j['id'] as int,
        problems: [for (final p in (j['problems'] as List?) ?? const []) p as String],
        proposal: (j['proposal'] as String?)?.trim().isEmpty ?? true ? null : (j['proposal'] as String).trim(),
      );
}

/// The take fixes of a line (`take` in `/lines`, the same words as the PATCH fields).
class LineTake {
  const LineTake(
      {this.newTake = false,
      this.strongerEmotion = false,
      this.emotionFrom,
      this.moreRoom = false,
      this.lowerOriginal = false,
      this.voiceBank = false});

  final bool newTake, strongerEmotion, moreRoom, lowerOriginal, voiceBank;
  final int? emotionFrom;

  factory LineTake.fromJson(Map<String, dynamic> j) => LineTake(
        newTake: j['new_take'] as bool? ?? false,
        strongerEmotion: j['stronger_emotion'] as bool? ?? false,
        emotionFrom: j['emotion_from'] as int?,
        moreRoom: j['more_room'] as bool? ?? false,
        lowerOriginal: j['lower_original'] as bool? ?? false,
        voiceBank: j['voice_bank'] as bool? ?? false,
      );

  /// In plain words: "new take, stronger emotion (like line 12), more room".
  String get text => [
        if (newTake) 'new take',
        if (strongerEmotion) 'stronger emotion',
        if (emotionFrom != null) 'emotion like line $emotionFrom',
        if (moreRoom) 'more room',
        if (lowerOriginal) 'original voice lower',
        if (voiceBank) "the character's voice",
      ].join(', ');
}

/// `GET /v1/jobs/{id}/lines/{line}/voices`: who the line's original voice sounds like.
class VoiceMatch {
  const VoiceMatch(this.character, this.score);

  final String character;
  final double score;

  factory VoiceMatch.fromJson(Map<String, dynamic> j) =>
      VoiceMatch(j['character'] as String, (j['score'] as num?)?.toDouble() ?? 0);
}

/// `POST /v1/jobs/{id}/lines/{line}/adapt`: a proposed English line (not saved).
class AdaptedLine {
  const AdaptedLine({required this.line, required this.dubText, this.words = ''});

  final int line;
  final String dubText, words;

  factory AdaptedLine.fromJson(Map<String, dynamic> j) =>
      AdaptedLine(line: j['line'] as int, dubText: j['dub_text'] as String? ?? '', words: j['words'] as String? ?? '');
}

/// One fix proposed by `POST /v1/jobs/{id}/describe`.
class ProposedFix {
  const ProposedFix({required this.line, required this.kind, required this.change, this.why = ''});

  final int line;
  final String kind; // wrong_voice | wrong_words | too_fast | cut_off | wrong_emotion | keep_original
  final Map<String, Object?> change; // the PATCH fields
  final String why;

  factory ProposedFix.fromJson(Map<String, dynamic> j) => ProposedFix(
        line: j['line'] as int,
        kind: j['kind'] as String,
        change: ((j['change'] as Map?) ?? const {}).cast<String, Object?>(),
        why: j['why'] as String? ?? '',
      );
}

class ProposedName {
  const ProposedName({required this.name, required this.say, this.lines = const [], this.why = ''});

  final String name, say, why;
  final List<int> lines;

  factory ProposedName.fromJson(Map<String, dynamic> j) => ProposedName(
        name: j['name'] as String,
        say: j['say'] as String,
        lines: [for (final i in (j['lines'] as List?) ?? const []) i as int],
        why: j['why'] as String? ?? '',
      );
}

class Described {
  const Described({this.fixes = const [], this.names = const [], this.note = ''});

  final List<ProposedFix> fixes;
  final List<ProposedName> names;
  final String note;

  factory Described.fromJson(Map<String, dynamic> j) => Described(
        fixes: [for (final f in (j['fixes'] as List?) ?? const []) ProposedFix.fromJson((f as Map).cast())],
        names: [for (final n in (j['names'] as List?) ?? const []) ProposedName.fromJson((n as Map).cast())],
        note: j['note'] as String? ?? '',
      );
}

/// One earlier version of a line (`/lines/{line}/versions`).
class LineVersion {
  const LineVersion({
    required this.version,
    required this.dubText,
    this.character,
    this.emotion,
    this.skip = false,
    this.take,
    this.audio = false,
  });

  final int version;
  final String dubText;
  final String? character, emotion;
  final bool skip, audio;
  final LineTake? take;

  factory LineVersion.fromJson(Map<String, dynamic> j) => LineVersion(
        version: j['version'] as int,
        dubText: j['dub_text'] as String? ?? '',
        character: j['character'] as String?,
        emotion: j['emotion'] as String?,
        skip: j['skip'] as bool? ?? false,
        take: j['take'] is Map ? LineTake.fromJson((j['take'] as Map).cast()) : null,
        audio: j['audio'] as bool? ?? false,
      );
}

/// The quick-fix kinds in plain words (timeline menu, proposals).
String fixKindText(String k) => switch (k) {
      'wrong_voice' => 'Wrong voice',
      'wrong_words' => 'Wrong words',
      'too_fast' => 'Too fast',
      'cut_off' => 'Cut off',
      'wrong_emotion' => 'Wrong emotion',
      'keep_original' => 'Keep original',
      final other => other.replaceAll('_', ' '),
    };

class LinesInfo {
  const LinesInfo({
    required this.lines,
    this.dubbed = false,
    this.evaluated = false,
    this.seriesName,
    this.seriesId,
    this.characters = const [],
    this.speakers,
    this.voices = const [],
    this.voicesNote,
    this.improve,
  });

  /// "3 minor characters had too little speech to copy, so Kodama gave them matching voices." (null: none).
  final VoicesNote? voicesNote;

  /// M7e: "Improve n lines with the best model?" (null: nothing to offer now).
  final ImproveOffer? improve;

  final List<ReviewLine> lines;
  final bool dubbed, evaluated;
  final String? seriesName;
  final String? seriesId;
  final List<String> characters;

  /// Where the speaker names come from, with a warning when they could not be identified.
  final SpeakersInfo? speakers;

  /// Each character's voice reference from the GPU run (or why there is none).
  final List<VoiceRef> voices;

  factory LinesInfo.fromJson(Map<String, dynamic> j) => LinesInfo(
        lines: [for (final l in (j['lines'] as List?) ?? const []) ReviewLine.fromJson((l as Map).cast())],
        dubbed: j['dubbed'] as bool? ?? false,
        evaluated: j['evaluated'] as bool? ?? false,
        seriesName: (j['series'] as Map?)?['name'] as String?,
        seriesId: (j['series'] as Map?)?['id'] as String?,
        characters: [for (final c in (j['characters'] as List?) ?? const []) c as String],
        speakers: j['speakers'] is Map ? SpeakersInfo.fromJson((j['speakers'] as Map).cast()) : null,
        voices: [for (final v in (j['voices'] as List?) ?? const []) VoiceRef.fromJson((v as Map).cast())],
        voicesNote: j['voices_note'] is Map ? VoicesNote.fromJson((j['voices_note'] as Map).cast()) : null,
        improve: j['improve'] is Map ? ImproveOffer.fromJson((j['improve'] as Map).cast()) : null,
      );
}

/// `speakers` of `GET /v1/jobs/{id}/lines`.
class SpeakersInfo {
  const SpeakersInfo({
    this.source,
    this.model,
    this.warningMessage,
    this.warningAction,
    this.warningDetails,
    this.warningCode,
    this.retryAt,
    this.namedAgainAt,
    this.namedAgain = const [],
  });

  /// `subtitles`, `subtitles + language model`, `language model` or `none`.
  final String? source;
  final String? model;
  final String? warningMessage, warningAction;

  /// The technical words (model, why it failed), shown behind "Details".
  final String? warningDetails;

  /// `llm_quota` when Gemini's free daily limit was the reason.
  final String? warningCode;

  /// When that limit resets (the engine names the speakers again by itself after it).
  final DateTime? retryAt;

  /// The speakers were named automatically after the reset: when, and the lines whose voice changes (pending).
  final DateTime? namedAgainAt;
  final List<int> namedAgain;

  bool get hasWarning => warningMessage != null;
  bool get quota => warningCode == 'llm_quota';

  static DateTime? _time(Object? v) =>
      v is num ? DateTime.fromMillisecondsSinceEpoch((v * 1000).round()) : null;

  factory SpeakersInfo.fromJson(Map<String, dynamic> j) {
    final w = j['warning'] is Map ? (j['warning'] as Map).cast<String, dynamic>() : null;
    final again = j['named_again'] is Map ? (j['named_again'] as Map).cast<String, dynamic>() : null;
    return SpeakersInfo(
      source: j['source'] as String?,
      model: j['model'] as String?,
      warningMessage: w?['message'] as String?,
      warningAction: w?['action'] as String?,
      warningDetails: w?['details'] as String?,
      warningCode: w?['code'] as String?,
      retryAt: _time(w?['retry_at']),
      namedAgainAt: _time(again?['at']),
      namedAgain: [for (final i in (again?['changed'] as List?) ?? const []) i as int],
    );
  }
}

/// `voices_note` of `GET /v1/jobs/{id}/lines`: characters that got a matching voice (too little speech of their own).
class VoicesNote {
  const VoicesNote({required this.message, this.characters = const []});

  final String message;
  final List<String> characters;

  factory VoicesNote.fromJson(Map<String, dynamic> j) => VoicesNote(
        message: j['message'] as String? ?? '',
        characters: [for (final c in (j['characters'] as List?) ?? const []) c as String],
      );
}

/// `GET|PUT /v1/jobs/{id}/review`: Watch & review work saved in the engine (kept across quits and restarts).
class ReviewWork {
  const ReviewWork({
    this.fixes = const {},
    this.names = const {},
    this.marks = const [],
    this.drafts = const {},
    this.clarityDismissed = false,
    this.running = const {},
    this.runningNames = const {},
    this.runningIds = const [],
    this.queued = const [],
  });

  /// The fixes of the re-dub running now (as saved; shown "Re-dubbing…", locked), its names and lines.
  final Map<int, Map<String, Object?>> running;
  final Map<String, String?> runningNames;
  final List<int> runningIds;

  /// "Apply when this finishes": lines of the next batch (empty: none queued).
  final List<int> queued;

  /// Line id → the fix as the app saved it (the PATCH /lines words).
  final Map<int, Map<String, Object?>> fixes;

  /// Name → how to say it (`null`: back to automatic).
  final Map<String, String?> names;
  final List<int> marks;

  /// Line id → half-typed text in the line editor.
  final Map<int, String> drafts;
  final bool clarityDismissed;

  bool get isEmpty => fixes.isEmpty && names.isEmpty && marks.isEmpty && drafts.isEmpty && !clarityDismissed;

  factory ReviewWork.fromJson(Map<String, dynamic> j) => ReviewWork(
        fixes: {
          for (final e in ((j['fixes'] as Map?) ?? const {}).entries)
            if (int.tryParse('${e.key}') != null && e.value is Map)
              int.parse('${e.key}'): (e.value as Map).cast<String, Object?>(),
        },
        names: {for (final e in ((j['names'] as Map?) ?? const {}).entries) '${e.key}': e.value as String?},
        marks: [for (final i in (j['marks'] as List?) ?? const []) if (i is int) i],
        drafts: {
          for (final e in ((j['drafts'] as Map?) ?? const {}).entries)
            if (int.tryParse('${e.key}') != null && e.value is String) int.parse('${e.key}'): e.value as String,
        },
        clarityDismissed: j['clarity_dismissed'] as bool? ?? false,
        running: _fixMap((j['running'] as Map?)?['fixes']),
        runningNames: {
          for (final e in (((j['running'] as Map?)?['names'] as Map?) ?? const {}).entries) '${e.key}': e.value as String?,
        },
        runningIds: [for (final i in ((j['running'] as Map?)?['line_ids'] as List?) ?? const []) if (i is int) i],
        queued: [for (final i in ((j['queued'] as Map?)?['line_ids'] as List?) ?? const []) if (i is int) i],
      );

  static Map<int, Map<String, Object?>> _fixMap(Object? raw) => {
        for (final e in ((raw as Map?) ?? const {}).entries)
          if (int.tryParse('${e.key}') != null && e.value is Map) int.parse('${e.key}'): (e.value as Map).cast<String, Object?>(),
      };
}

/// One entry of `voices` of `GET /v1/jobs/{id}/lines`.
class VoiceRef {
  const VoiceRef({required this.character, this.lines = 0, this.referenceLines = const [], this.seconds, this.warning});

  final String character;
  final int lines;

  /// The original lines the reference was cut from (empty: no reference).
  final List<int> referenceLines;
  final double? seconds;
  final String? warning;

  factory VoiceRef.fromJson(Map<String, dynamic> j) {
    final r = j['reference'] is Map ? (j['reference'] as Map).cast<String, dynamic>() : null;
    return VoiceRef(
      character: j['character'] as String,
      lines: j['lines'] as int? ?? 0,
      referenceLines: [for (final i in (r?['lines'] as List?) ?? const []) i as int],
      seconds: (r?['seconds'] as num?)?.toDouble(),
      warning: j['warning'] as String?,
    );
  }
}

/// The quick fix a flag points to (clicking the flag opens it), or null for "pick one".
String? fixForFlag(String f) => switch (f) {
      'wrong_words' || 'too_short' || 'japanese_left' => 'wrong_words',
      'too_long' => 'too_fast',
      'weak_delivery' => 'wrong_emotion',
      'wrong_voice?' || 'weak_voice_match' || 'voice_mismatch' || 'inconsistent_voice' => 'wrong_voice',
      'timing' || 'no_voice' => 'cut_off',
      _ => null,
    };

/// What may be wrong with a line, as ONE short line for its Fix menu (null: nothing), e.g.
/// "Possible problems: no voice · unclear words (heard 'Haruka!')". The engine's still-failing `checks` when it sends
/// them, else the strong flags (an older engine).
String? problemsLine(ReviewLine l, {List<String> extra = const []}) {
  final codes = [...(l.checks.isNotEmpty ? l.checks : l.flags), ...extra]; // extra: the clarity check's (v1.0.8)
  final seen = <String>{};
  final parts = [
    for (final c in codes)
      if (_problem(c, l) case final p? when seen.add(p)) p,
  ];
  if (parts.isEmpty) return null;
  return 'Possible problem${parts.length == 1 ? '' : 's'}: ${parts.join(' · ')}';
}

String? _problem(String c, ReviewLine l) {
  final heard = l.heard?.trim() ?? '';
  return switch (c) {
    'no_voice' || 'not_dubbed' => 'no voice',
    'wrong_words' => heard.isEmpty ? 'unclear words' : "unclear words (heard '$heard')",
    'too_long' || 'length' => 'too long for the moment',
    'too_short' => 'too short for the moment',
    'timing' => 'starts or ends at the wrong moment',
    'japanese_left' => 'Japanese still heard',
    'shortened' => 'shortened too much',
    'name_lost' => 'a name was dropped',
    'question_lost' => 'no longer a question',
    // v1.0.8: no name: the check compares the dub with this line's own original audio
    'wrong_voice?' || 'weak_voice_match' || 'voice_mismatch' => "doesn't sound like the original speaker",
    'inconsistent_voice' => 'voice differs from other lines',
    'weak_delivery' => 'flat or wrong emotion',
    'loudness' => 'too loud or quiet',
    _ => null,
  };
}

/// One name of `GET /v1/jobs/{id}/names`.
class NameInfo {
  const NameInfo({required this.name, required this.say, this.setByYou = false, this.lines = const []});

  final String name, say;
  final bool setByYou;
  final List<int> lines;

  factory NameInfo.fromJson(Map<String, dynamic> j) => NameInfo(
        name: j['name'] as String,
        say: j['say'] as String? ?? j['name'] as String,
        setByYou: j['set_by'] == 'you',
        lines: [for (final i in (j['lines'] as List?) ?? const []) i as int],
      );
}

/// `GET /v1/jobs/{id}/redub?line_ids=…`.
class RedubEstimate {
  const RedubEstimate({required this.lines, required this.totalS, required this.setupS, required this.summary});

  final int lines, totalS, setupS;
  final String summary;

  factory RedubEstimate.fromJson(Map<String, dynamic> j) => RedubEstimate(
        lines: j['lines'] as int? ?? 0,
        totalS: (j['total_s'] as num?)?.round() ?? 0,
        setupS: (j['setup_s'] as num?)?.round() ?? 0,
        summary: j['summary'] as String? ?? '',
      );
}

/// Evaluator / GPU flags in plain words (shown on a line).
String flagText(String f) => switch (f) {
      'too_long' => 'Too fast or cut',
      'too_short' => 'Too short',
      'wrong_voice?' => 'Maybe the wrong voice',
      'weak_voice_match' || 'voice_mismatch' => "Doesn't sound like the original speaker",
      'inconsistent_voice' => 'Voice differs from other lines',
      'timing' => 'Timing off',
      'wrong_words' => 'Words not clear',
      'japanese_left' => 'Japanese still audible',
      'loudness' => 'Too loud or quiet',
      'weak_delivery' => 'Flat or wrong emotion',
      'no_voice' => 'No voice heard',
      'not_dubbed' => "Couldn't dub this line",
      final other => other.replaceAll('_', ' '),
    };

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

  /// The first audio track that is not the AI dub (the original voices).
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
  });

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
      );
}

/// The take fixes of a line (`take` in `/lines`, the same words as the PATCH fields).
class LineTake {
  const LineTake({this.newTake = false, this.strongerEmotion = false, this.emotionFrom, this.moreRoom = false});

  final bool newTake, strongerEmotion, moreRoom;
  final int? emotionFrom;

  factory LineTake.fromJson(Map<String, dynamic> j) => LineTake(
        newTake: j['new_take'] as bool? ?? false,
        strongerEmotion: j['stronger_emotion'] as bool? ?? false,
        emotionFrom: j['emotion_from'] as int?,
        moreRoom: j['more_room'] as bool? ?? false,
      );

  /// In plain words: "new take, stronger emotion (like line 12), more room".
  String get text => [
        if (newTake) 'new take',
        if (strongerEmotion) 'stronger emotion',
        if (emotionFrom != null) 'emotion like line $emotionFrom',
        if (moreRoom) 'more room',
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
    this.improve,
  });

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

/// What the AI noticed about a line, in plain words, for the top of its Fix menu (strong flags only; empty when the
/// AI noticed nothing). E.g. "The AI thinks the words may be unclear — heard 'Giza!'".
List<String> aiNotes(ReviewLine l) {
  final who = l.character == null || l.character == 'unknown' ? 'the character' : l.character!;
  final seen = <String>{};
  return [
    for (final f in l.flags)
      if (_aiNote(f, l, who) case final n? when seen.add(n)) n,
  ];
}

String? _aiNote(String f, ReviewLine l, String who) {
  final what = switch (f) {
    'wrong_words' => 'the words may be unclear${l.heard != null && l.heard!.trim().isNotEmpty ? ' — heard \'${l.heard!.trim()}\'' : ''}',
    'too_long' => 'the line may be too fast or cut off',
    'too_short' => 'the line may be too short for the moment',
    'wrong_voice?' || 'weak_voice_match' || 'voice_mismatch' => "the voice may not sound like $who",
    'inconsistent_voice' => "the voice may differ from $who's other lines",
    'timing' => 'the line may start or end at the wrong moment',
    'japanese_left' => 'some Japanese may still be heard under the dub',
    'loudness' => 'the line may be too loud or too quiet',
    'weak_delivery' => 'the emotion may be flat or wrong',
    'no_voice' => 'no voice may be heard in the dub',
    _ => null,
  };
  return what == null ? null : 'The AI thinks $what${what.endsWith("'") ? '' : '.'}';
}

/// The fix to preselect in a line's Fix menu from what the AI noticed (null: none).
String? aiFix(ReviewLine l) {
  for (final k in const ['wrong_words', 'wrong_emotion', 'wrong_voice', 'too_fast', 'cut_off']) {
    if (l.flags.any((f) => fixForFlag(f) == k)) return k;
  }
  return null;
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
      'weak_voice_match' || 'voice_mismatch' => "Doesn't sound like the character",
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

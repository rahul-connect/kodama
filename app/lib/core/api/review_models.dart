// M5 player + review: the shapes of /media, /lines, /names and the re-dub estimate (docs/API.md).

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
    this.warnings = const [],
    this.heard,
    this.pending = false,
  });

  final int id;
  final double start, end;
  final String subText, dubText;
  final String? character, emotion;
  final bool skip;
  final List<String> flags;
  final List<String> warnings;
  final String? heard;

  /// Fixed but not re-dubbed yet (saved in the engine).
  final bool pending;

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
        warnings: [for (final w in (j['warnings'] as List?) ?? const []) w as String],
        heard: j['heard'] as String?,
        pending: j['pending'] as bool? ?? false,
      );
}

class LinesInfo {
  const LinesInfo({
    required this.lines,
    this.dubbed = false,
    this.evaluated = false,
    this.seriesName,
    this.characters = const [],
  });

  final List<ReviewLine> lines;
  final bool dubbed, evaluated;
  final String? seriesName;
  final List<String> characters;

  factory LinesInfo.fromJson(Map<String, dynamic> j) => LinesInfo(
        lines: [for (final l in (j['lines'] as List?) ?? const []) ReviewLine.fromJson((l as Map).cast())],
        dubbed: j['dubbed'] as bool? ?? false,
        evaluated: j['evaluated'] as bool? ?? false,
        seriesName: (j['series'] as Map?)?['name'] as String?,
        characters: [for (final c in (j['characters'] as List?) ?? const []) c as String],
      );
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
      final other => other.replaceAll('_', ' '),
    };

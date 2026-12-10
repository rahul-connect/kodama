/// M6b `POST /v1/source`: a video's tracks and how its English is made (docs/API.md).
class SourceTrack {
  const SourceTrack({required this.index, this.language, this.kind = 'text', this.number, this.sure = true, this.note});

  final int? index;
  final String? language;

  /// M8b audio: "track N" as the user counts them (1 = first audio track).
  final int? number;

  /// M8b audio: the speech was heard clearly in [language] (false: "?", never blocks).
  final bool sure;

  /// M8b audio: "The track is labelled English, but the speech is Thai."
  final String? note;

  /// Subtitles: `text` or `image`.
  final String kind;

  factory SourceTrack.fromJson(Map<String, dynamic> j) => SourceTrack(
        index: (j['index'] as num?)?.toInt(),
        language: j['language'] as String?,
        kind: j['kind'] as String? ?? 'text',
        number: (j['number'] as num?)?.toInt(),
        sure: j['sure'] as bool? ?? true,
        note: j['note'] as String?,
      );
}

class SourceInfo {
  const SourceInfo({
    required this.mode,
    required this.summary,
    this.note,
    this.canDub = true,
    this.canSubtitle = false,
    this.reason,
    this.audioTrack,
    this.audio = const [],
    this.subtitles = const [],
    this.language,
    this.sure = true,
    this.otherAudio = const [],
    this.trackNote,
    this.canForce = false,
    this.kodamaJob,
  });

  /// M8b: the spoken language Kodama dubs from (two letters; the user can change it: "Audio: Japanese ▾").
  final String? language;

  /// The language was heard clearly; false shows "(?)" and never blocks.
  final bool sure;

  /// "Korean (track 2)", …: audio tracks kept in the output as they are.
  final List<String> otherAudio;
  final String? trackNote;

  /// Kodama decided "already English": "Dub anyway" is offered.
  final bool canForce;

  /// M8b: this file is a Kodama dub (its hidden job tag): reconnect instead of dubbing it again.
  final TaggedDub? kodamaJob;

  SourceTrack? get dubbedTrack => audio.where((a) => a.index == audioTrack).firstOrNull;

  /// `subtitles | translate | transcribe | english`, or null (no audio).
  final String? mode;

  /// "Japanese audio · English subtitles".
  final String summary;

  /// E.g. that the quality may be lower when the English is made from the speech.
  final String? note;
  final bool canDub;
  final bool canSubtitle;

  /// Why it cannot be dubbed (English already, no audio).
  final String? reason;
  final int? audioTrack;
  final List<SourceTrack> audio;
  final List<SourceTrack> subtitles;

  factory SourceInfo.fromJson(Map<String, dynamic> j) {
    final plan = (j['plan'] as Map?)?.cast<String, dynamic>() ?? const {};
    List<SourceTrack> tracks(Object? l) =>
        [for (final t in (l as List?) ?? const []) SourceTrack.fromJson((t as Map).cast<String, dynamic>())];
    return SourceInfo(
      mode: plan['mode'] as String?,
      summary: plan['summary'] as String? ?? '',
      note: plan['note'] as String?,
      canDub: plan['can_dub'] as bool? ?? false,
      canSubtitle: plan['can_subtitle'] as bool? ?? false,
      reason: plan['reason'] as String?,
      audioTrack: (plan['audio_track'] as num?)?.toInt(),
      audio: tracks(j['audio']),
      subtitles: tracks(j['subtitles']),
      language: plan['language'] as String?,
      sure: plan['sure'] as bool? ?? true,
      otherAudio: [for (final o in (plan['other_audio'] as List?) ?? const []) '$o'],
      trackNote: plan['track_note'] as String?,
      canForce: plan['can_force'] as bool? ?? false,
      kodamaJob: j['kodama_job'] is Map ? TaggedDub.fromJson((j['kodama_job'] as Map).cast<String, dynamic>()) : null,
    );
  }
}

/// M8b `kodama_job` of `POST /v1/source`: the job a dubbed MKV belongs to.
class TaggedDub {
  const TaggedDub({required this.id, this.known = false, this.cache = false, this.title, this.isOutput = false});

  final String id;

  /// The job is still in the Library.
  final bool known;

  /// Its dub cache is still there (Watch & review and Fix work); false: "Prepare again".
  final bool cache;
  final String? title;

  /// The file is already the job's output (nothing to reconnect).
  final bool isOutput;

  factory TaggedDub.fromJson(Map<String, dynamic> j) => TaggedDub(
        id: j['id'] as String,
        known: j['known'] as bool? ?? false,
        cache: j['cache'] as bool? ?? false,
        title: j['title'] as String?,
        isOutput: j['is_output'] as bool? ?? false,
      );
}

/// Languages offered in "Audio: … ▾" (two-letter codes the engine accepts).
const audioLanguages = {
  'ja': 'Japanese', 'ko': 'Korean', 'zh': 'Chinese', 'th': 'Thai', 'hi': 'Hindi', 'id': 'Indonesian',
  'vi': 'Vietnamese', 'tl': 'Filipino', 'es': 'Spanish', 'pt': 'Portuguese', 'fr': 'French', 'de': 'German',
  'it': 'Italian', 'ru': 'Russian', 'tr': 'Turkish', 'ar': 'Arabic', 'en': 'English',
};

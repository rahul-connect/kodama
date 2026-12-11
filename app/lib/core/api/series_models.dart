// M6: series and the series voice library (docs/API.md "Series", "Voice library"). Only documented fields.

Map<String, dynamic> _m(dynamic d) => (d as Map).cast<String, dynamic>();

class SeriesInfo {
  const SeriesInfo({
    required this.id,
    required this.name,
    this.aliases = const [],
    this.names = 0,
    this.characters = 0,
    this.sizeBytes = 0,
    this.lastUsed,
    this.keep = false,
    this.expiresAt,
  });

  final String id;
  final String name;
  final List<String> aliases;
  final int names;
  final int characters;
  final int sizeBytes;
  final DateTime? lastUsed;
  final bool keep;

  /// When the automatic cleanup deletes the voice library (null: kept, or no library).
  final DateTime? expiresAt;

  factory SeriesInfo.fromJson(Map<String, dynamic> j) => SeriesInfo(
        id: j['id'] as String,
        name: j['name'] as String,
        aliases: [for (final a in (j['aliases'] as List?) ?? const []) a as String],
        names: (j['names'] as num?)?.toInt() ?? 0,
        characters: (j['characters'] as num?)?.toInt() ?? 0,
        sizeBytes: (j['size_bytes'] as num?)?.toInt() ?? 0,
        lastUsed: DateTime.tryParse(j['last_used'] as String? ?? ''),
        keep: j['keep'] == true,
        expiresAt: DateTime.tryParse(j['expires_at'] as String? ?? ''),
      );
}

class SeriesRef {
  const SeriesRef(this.id, this.name);

  final String id;
  final String name;

  factory SeriesRef.fromJson(Map<String, dynamic> j) => SeriesRef(j['id'] as String, j['name'] as String);
}

/// `POST /v1/series/guess`: which series a video belongs to.
class SeriesGuess {
  const SeriesGuess({required this.series, required this.source, required this.isNew, this.fromFile = '', this.known = const []});

  final SeriesRef series;

  /// `known` | `language model` | `file name`.
  final String source;
  final bool isNew;
  final String fromFile;
  final List<SeriesRef> known;

  factory SeriesGuess.fromJson(Map<String, dynamic> j) => SeriesGuess(
        series: SeriesRef.fromJson(_m(j['series'])),
        source: j['source'] as String? ?? 'file name',
        isNew: j['new'] == true,
        fromFile: j['from_file'] as String? ?? '',
        known: [for (final k in (j['known'] as List?) ?? const []) SeriesRef.fromJson(_m(k))],
      );

  /// In plain words, for the confirm control.
  String get how => switch (source) {
        'known' => 'recognised from the file name',
        'language model' => isNew ? 'a new series (named by the AI)' : 'recognised by the AI',
        _ => 'a new series',
      };
}

class VoiceClip {
  const VoiceClip({
    required this.id,
    required this.seconds,
    this.text = '',
    this.episode = '',
    this.score = 0,
    this.inReference = false,
    this.fullRate = false,
  });

  final String id;
  final double seconds;
  final String text;
  final String episode;
  final double score;
  final bool inReference;
  final bool fullRate;

  factory VoiceClip.fromJson(Map<String, dynamic> j) => VoiceClip(
        id: j['id'] as String,
        seconds: (j['seconds'] as num?)?.toDouble() ?? 0,
        text: j['text'] as String? ?? '',
        episode: j['episode'] as String? ?? '',
        score: (j['score'] as num?)?.toDouble() ?? 0,
        inReference: j['in_reference'] == true,
        fullRate: j['full_rate'] == true,
      );
}

class VoiceReference {
  const VoiceReference({this.clips = const [], this.seconds = 0, this.quality = 'none', this.auto = true});

  final List<String> clips;
  final double seconds;

  /// `good` (≥ 6 s) | `usable` (3–6 s) | `none`.
  final String quality;
  final bool auto;

  factory VoiceReference.fromJson(Map<String, dynamic> j) => VoiceReference(
        clips: [for (final c in (j['clips'] as List?) ?? const []) c as String],
        seconds: (j['seconds'] as num?)?.toDouble() ?? 0,
        quality: j['quality'] as String? ?? 'none',
        auto: j['auto'] != false,
      );
}

class VoiceCharacter {
  const VoiceCharacter({
    required this.name,
    this.aliases = const [],
    this.clips = 0,
    this.episodes = 0,
    this.seconds = 0,
    this.reference = const VoiceReference(),
    this.warning,
    this.candidates = const [],
    this.locked = false,
  });

  final String name;

  /// M7e: the user chose or kept this voice: new episodes never pick another one.
  final bool locked;
  final List<String> aliases;
  final int clips;
  final int episodes;
  final double seconds;
  final VoiceReference reference;
  final String? warning;
  final List<VoiceClip> candidates;

  factory VoiceCharacter.fromJson(Map<String, dynamic> j) => VoiceCharacter(
        name: j['name'] as String,
        aliases: [for (final a in (j['aliases'] as List?) ?? const []) a as String],
        clips: (j['clips'] as num?)?.toInt() ?? 0,
        episodes: (j['episodes'] as num?)?.toInt() ?? 0,
        seconds: (j['seconds'] as num?)?.toDouble() ?? 0,
        reference: j['reference'] is Map ? VoiceReference.fromJson(_m(j['reference'])) : const VoiceReference(),
        warning: j['warning'] as String?,
        candidates: [for (final c in (j['candidates'] as List?) ?? const []) VoiceClip.fromJson(_m(c))],
        locked: j['locked'] == true,
      );
}

class SeriesVoices {
  const SeriesVoices(this.series, this.characters);

  final SeriesRef series;
  final List<VoiceCharacter> characters;

  factory SeriesVoices.fromJson(Map<String, dynamic> j) => SeriesVoices(
        SeriesRef.fromJson(_m(j['series'])),
        [for (final c in (j['characters'] as List?) ?? const []) VoiceCharacter.fromJson(_m(c))],
      );
}

/// One name of the series and how the voice says it.
class SeriesName {
  const SeriesName(this.name, this.say, {this.setBy = 'auto'});

  final String name;
  final String say;

  /// `auto` | `you`.
  final String setBy;

  factory SeriesName.fromJson(Map<String, dynamic> j) =>
      SeriesName(j['name'] as String, j['say'] as String? ?? j['name'] as String, setBy: j['set_by'] as String? ?? 'auto');
}

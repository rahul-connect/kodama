/// M6b `POST /v1/source`: a video's tracks and how its English is made (docs/API.md).
class SourceTrack {
  const SourceTrack({required this.index, this.language, this.kind = 'text'});

  final int? index;
  final String? language;

  /// Subtitles: `text` or `image`.
  final String kind;

  factory SourceTrack.fromJson(Map<String, dynamic> j) => SourceTrack(
        index: (j['index'] as num?)?.toInt(),
        language: j['language'] as String?,
        kind: j['kind'] as String? ?? 'text',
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
  });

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
    );
  }
}

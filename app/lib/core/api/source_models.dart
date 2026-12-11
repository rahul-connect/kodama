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

  /// The language was heard clearly; false shows "(probably)" and never blocks.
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

/// One video of `POST /v1/estimate`: the whole video, or a clip (`start` + `duration` seconds).
class EstimateRequest {
  const EstimateRequest(this.file, {this.start, this.duration, this.subtitlesOnly = false});
  final String file;
  final String? start;
  final double? duration;
  final bool subtitlesOnly;

  Map<String, dynamic> toJson() => {
        'file': file,
        if (start != null) 'start': start,
        if (duration != null) 'duration': duration,
        if (subtitlesOnly) 'subtitles_only': true,
      };
}

/// One row's estimate (`videos[]` of `POST /v1/estimate`).
class VideoEstimate {
  const VideoEstimate({required this.file, this.gpuMinutes, this.colabUnits, this.failed = false, this.videoS});
  final String file;

  /// The video's (or the clip's) length in seconds.
  final double? videoS;
  final double? gpuMinutes;
  final double? colabUnits;
  final bool failed;

  factory VideoEstimate.fromJson(Map<String, dynamic> j) => VideoEstimate(
        file: j['file'] as String? ?? '',
        gpuMinutes: (j['gpu_minutes'] as num?)?.toDouble(),
        colabUnits: (j['colab_units'] as num?)?.toDouble(),
        failed: j['error'] != null,
        videoS: (j['video_s'] as num?)?.toDouble(),
      );

  /// "About 9 min GPU · 0.3 Colab units", "No GPU needed".
  String get text {
    final g = gpuMinutes ?? 0;
    final gpu = g <= 0 ? 'No GPU needed' : g < 1 ? 'Under 1 min GPU' : 'About ${g.round()} min GPU';
    return colabUnits == null || g <= 0 ? gpu : '$gpu · ${colabUnits!.toStringAsFixed(1)} Colab units';
  }
}

/// `POST /v1/estimate`: every row and the batch ("About 12 min GPU · 0.8 Colab units · fits today's limit").
class BatchEstimate {
  const BatchEstimate(
      {this.videos = const [],
      this.text = '',
      this.fits = true,
      this.llmNote,
      this.colabUnits,
      this.unitsLimit,
      this.unitsShare,
      this.large = false});
  final List<VideoEstimate> videos;
  final double? colabUnits;

  /// The monthly quota in Colab compute units and the share of it this batch uses (null: hours or no quota).
  final double? unitsLimit;
  final double? unitsShare;

  /// More than 10 units or 10 % of the month: shown in orange, Dub asks first.
  final bool large;

  /// "about 18% of this month's 100".
  String? get shareText {
    if (unitsShare == null || unitsLimit == null) return null;
    final pct = (unitsShare! * 100).round();
    return '${pct < 1 ? 'under 1%' : 'about $pct%'} of this month\'s ${unitsLimit!.toStringAsFixed(0)}';
  }
  final String text;
  final bool fits;
  final String? llmNote;

  factory BatchEstimate.fromJson(Map<String, dynamic> j) {
    final t = (j['total'] as Map?)?.cast<String, dynamic>() ?? const {};
    return BatchEstimate(
      videos: [for (final v in (j['videos'] as List?) ?? const []) VideoEstimate.fromJson((v as Map).cast<String, dynamic>())],
      text: t['text'] as String? ?? '',
      fits: t['fits'] as bool? ?? true,
      llmNote: t['llm_note'] as String?,
      colabUnits: (t['colab_units'] as num?)?.toDouble(),
      unitsLimit: (t['units_limit'] as num?)?.toDouble(),
      unitsShare: (t['units_share'] as num?)?.toDouble(),
      large: t['large'] as bool? ?? false,
    );
  }
}

/// One row of the add-videos list (`GET` / `PUT /v1/drafts`): the file and every choice on its row.
class VideoDraft {
  const VideoDraft(this.file,
      {this.exists = true,
      this.ticked = true,
      this.clipStart,
      this.clipEnd,
      this.subtitlesOnly = false,
      this.language,
      this.audioTrack,
      this.series,
      this.dubAnyway = false});
  final String file;

  /// The file is still there (false: moved or deleted → "File not found").
  final bool exists;
  final bool ticked;

  /// "Only a clip": as typed (null: the whole video).
  final String? clipStart;
  final String? clipEnd;
  final bool subtitlesOnly;
  final String? language;
  final int? audioTrack;
  final String? series;
  final bool dubAnyway;

  factory VideoDraft.fromJson(Map<String, dynamic> j) {
    final c = (j['choices'] as Map?)?.cast<String, dynamic>() ?? const {};
    final clip = (c['clip'] as Map?)?.cast<String, dynamic>();
    return VideoDraft(
      j['file'] as String? ?? '',
      exists: j['exists'] as bool? ?? true,
      ticked: c['ticked'] as bool? ?? true,
      clipStart: clip == null ? null : '${clip['start'] ?? ''}',
      clipEnd: clip == null ? null : '${clip['end'] ?? ''}',
      subtitlesOnly: c['subtitles_only'] as bool? ?? false,
      language: c['language'] as String?,
      audioTrack: (c['audio_track'] as num?)?.toInt(),
      series: c['series'] as String?,
      dubAnyway: c['dub_anyway'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'file': file,
        'choices': {
          'ticked': ticked,
          'clip': clipStart == null ? null : {'start': clipStart, 'end': clipEnd ?? ''},
          'subtitles_only': subtitlesOnly,
          'language': language,
          'audio_track': audioTrack,
          'series': series,
          'dub_anyway': dubAnyway,
        },
      };
}

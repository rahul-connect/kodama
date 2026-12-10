/// M7e part 1 (docs/API.md "M7e part 1"): the best-model choice, the improve offer, translation style per series,
/// "What happened?". Only documented fields.
library;

import 'review_models.dart' show RedubEstimate;

Map<String, dynamic> _m(Object? d) => (d as Map? ?? const {}).cast<String, dynamic>();

/// One model the user can pick ("Continue with Groq (Good)").
class LlmOption {
  const LlmOption({required this.provider, required this.label, this.grade});

  final String provider, label;
  final String? grade;

  factory LlmOption.fromJson(Map<String, dynamic> j) => LlmOption(
    provider: j['provider'] as String? ?? '',
    label: j['label'] as String? ?? '',
    grade: j['grade'] as String?,
  );
}

/// `job.llm_choice`: the best model isn't available for a quality step; the user chooses how to go on.
class LlmChoice {
  const LlmChoice({required this.best, required this.next, this.others = const [], this.resetAt});

  final String best;
  final LlmOption next;
  final List<LlmOption> others;
  final DateTime? resetAt;

  factory LlmChoice.fromJson(Map<String, dynamic> j) => LlmChoice(
    best: j['best'] as String? ?? 'the best model',
    next: LlmOption.fromJson(_m(j['next'])),
    others: [for (final o in (j['others'] as List?) ?? const []) LlmOption.fromJson(_m(o))],
    resetAt: j['reset_at'] is num ? DateTime.fromMillisecondsSinceEpoch(((j['reset_at'] as num) * 1000).round()) : null,
  );
}

/// `improve` of `/lines` and `GET /v1/jobs/{id}/improve`.
class ImproveOffer {
  const ImproveOffer({required this.count, this.lineIds = const [], this.model, this.grade, this.estimate});

  final int count;
  final List<int> lineIds;
  final String? model, grade;
  final RedubEstimate? estimate;

  factory ImproveOffer.fromJson(Map<String, dynamic> j) => ImproveOffer(
    count: j['count'] as int? ?? 0,
    lineIds: [for (final i in (j['line_ids'] as List?) ?? const []) i as int],
    model: j['model'] as String?,
    grade: j['grade'] as String?,
    estimate: j['estimate'] is Map ? RedubEstimate.fromJson(_m(j['estimate'])) : null,
  );
}

/// A series' translation style.
class TranslationStyle {
  const TranslationStyle({this.honorifics = 'drop', this.register = 'casual', this.language = 'mild'});

  final String honorifics, register, language;

  Map<String, String> toJson() => {'honorifics': honorifics, 'register': register, 'language': language};

  TranslationStyle copyWith({String? honorifics, String? register, String? language}) => TranslationStyle(
    honorifics: honorifics ?? this.honorifics,
    register: register ?? this.register,
    language: language ?? this.language,
  );

  factory TranslationStyle.fromJson(Map<String, dynamic> j) => TranslationStyle(
    honorifics: j['honorifics'] as String? ?? 'drop',
    register: j['register'] as String? ?? 'casual',
    language: j['language'] as String? ?? 'mild',
  );

  /// "Drop honorifics · casual · mild language".
  String get summary => '${honorifics == 'keep' ? 'Keep' : 'Drop'} honorifics · $register · $language language';

  @override
  bool operator ==(Object other) =>
      other is TranslationStyle &&
      other.honorifics == honorifics &&
      other.register == register &&
      other.language == language;

  @override
  int get hashCode => Object.hash(honorifics, register, language);
}

/// One finished episode a style change can alter.
class StyleRedub {
  const StyleRedub({required this.job, required this.title, this.lineIds = const [], this.estimate});

  final String job, title;
  final List<int> lineIds;
  final RedubEstimate? estimate;

  factory StyleRedub.fromJson(Map<String, dynamic> j) => StyleRedub(
    job: j['job'] as String? ?? '',
    title: j['title'] as String? ?? '',
    lineIds: [for (final i in (j['line_ids'] as List?) ?? const []) i as int],
    estimate: j['estimate'] is Map ? RedubEstimate.fromJson(_m(j['estimate'])) : null,
  );
}

/// `GET|PUT /v1/series/{id}/style`.
class StyleInfo {
  const StyleInfo({required this.seriesId, required this.seriesName, required this.style, this.redub = const []});

  final String seriesId, seriesName;
  final TranslationStyle style;
  final List<StyleRedub> redub;

  int get lines => redub.fold(0, (n, r) => n + r.lineIds.length);
  int get seconds => redub.fold(0, (n, r) => n + (r.estimate?.totalS ?? 0));

  factory StyleInfo.fromJson(Map<String, dynamic> j) => StyleInfo(
    seriesId: _m(j['series'])['id'] as String? ?? '',
    seriesName: _m(j['series'])['name'] as String? ?? '',
    style: TranslationStyle.fromJson(_m(j['style'])),
    redub: [for (final r in (j['redub'] as List?) ?? const []) StyleRedub.fromJson(_m(r))],
  );
}

/// `POST /v1/jobs/{id}/explain`.
class Explained {
  const Explained({required this.explanation, this.steps = const [], this.fromLlm = false, this.sent = const []});

  final String explanation;
  final List<String> steps;
  final bool fromLlm;

  /// Exactly the (scrubbed) lines that went to the language model.
  final List<String> sent;

  factory Explained.fromJson(Map<String, dynamic> j) => Explained(
    explanation: j['explanation'] as String? ?? '',
    steps: [for (final s in (j['steps'] as List?) ?? const []) '$s'],
    fromLlm: j['source'] == 'llm',
    sent: [for (final s in (j['sent'] as List?) ?? const []) '$s'],
  );
}

/// The series id the engine uses (`s_<slug>`), also for a series named on the add-video card but not saved yet.
String seriesIdOf(String name) =>
    's_${name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '')}';

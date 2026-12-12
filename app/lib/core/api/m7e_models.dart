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

/// A model id as people say it: `groq/openai/gpt-oss-120b` → "GPT-OSS 120B on Groq", `gemini-3.8-flash` →
/// "Gemini 3.8 Flash", `claude-sonnet-5-5` → "Claude Sonnet 5.5". Used wherever the app names a model.
String modelName(String? id) {
  if (id == null || id.trim().isEmpty) return 'the best model';
  if (id.trim().contains(' ')) return id.trim(); // already words ("the best model", a custom server's name)
  const hosts = {'groq': 'Groq', 'openrouter': 'OpenRouter', 'custom': 'your own server', 'ollama': 'Ollama',
      'lmstudio': 'LM Studio'};
  final parts = id.trim().split('/');
  final host = parts.length > 1 ? hosts[parts.first.toLowerCase()] : null;
  final words = <String>[];
  final num = RegExp(r'^\d+(\.\d+)?$');
  for (final w in parts.last.split(':').first.split(RegExp(r'[-_ ]+'))) { // "…:free" is a variant tag
    if (w.isEmpty || RegExp(r'^\d{6,}$').hasMatch(w) || w.toLowerCase() == 'latest') continue; // dates, "latest"
    final low = w.toLowerCase();
    if (words.isNotEmpty && RegExp(r'^\d+$').hasMatch(w) && num.hasMatch(words.last) && !words.last.contains('.')) {
      words[words.length - 1] = '${words.last}.$w'; // claude-sonnet-5-5 → 5.5
      continue;
    }
    words.add(switch (low) {
      'gpt' || 'oss' || 'ai' => low.toUpperCase(),
      _ when RegExp(r'^\d+(\.\d+)?[bkm]$').hasMatch(low) => low.toUpperCase(), // 120b → 120B
      _ when RegExp(r'^\d').hasMatch(w) => w,
      _ => w[0].toUpperCase() + w.substring(1),
    });
  }
  final name = words.join(' ').replaceAll('GPT OSS', 'GPT-OSS').replaceAllMapped(RegExp(r'GPT (\d)'), (m) => 'GPT-${m[1]}');
  return host == null ? name : '$name on $host';
}

/// `job.llm_choice`: the best model isn't available for a quality step; the user chooses how to go on.
class LlmChoice {
  const LlmChoice(
      {required this.best,
      required this.next,
      this.others = const [],
      this.resetAt,
      this.continueAt,
      this.reason,
      this.reasonText});

  final String best;

  /// The real reason: `daily_limit` · `minute_limit` · `down`, and in words ("Google Gemini's free daily limit is
  /// used up"); never "busy".
  final String? reason;
  final String? reasonText;

  String get why => reasonText ?? 'the best language model isn\'t available';
  final LlmOption next;
  final List<LlmOption> others;
  final DateTime? resetAt;

  /// v1.0.4: nobody chooses by then → the job continues with [next] by itself (null: it only waits).
  final DateTime? continueAt;

  factory LlmChoice.fromJson(Map<String, dynamic> j) => LlmChoice(
    best: j['best'] as String? ?? 'the best model',
    next: LlmOption.fromJson(_m(j['next'])),
    others: [for (final o in (j['others'] as List?) ?? const []) LlmOption.fromJson(_m(o))],
    resetAt: j['reset_at'] is num ? DateTime.fromMillisecondsSinceEpoch(((j['reset_at'] as num) * 1000).round()) : null,
    continueAt:
        j['continue_at'] is num ? DateTime.fromMillisecondsSinceEpoch(((j['continue_at'] as num) * 1000).round()) : null,
    reason: j['reason'] as String?,
    reasonText: j['reason_text'] as String?,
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

// ---------------------------------------------------------------- M7e part 2 (docs/API.md "M7e part 2")

/// One proposed change of Ask Kodama: `lines` (PATCH fields in [change]), `name`, `style` or `voice`.
class AskItem {
  const AskItem({
    required this.id,
    required this.type,
    required this.label,
    this.lines = const [],
    this.change = const {},
    this.name,
    this.say,
    this.style,
    this.character,
  });

  final int id;
  final String type, label;
  final List<int> lines;
  final Map<String, Object?> change;
  final String? name, say, character;
  final TranslationStyle? style;

  factory AskItem.fromJson(Map<String, dynamic> j) => AskItem(
    id: (j['id'] as num?)?.toInt() ?? 0,
    type: j['type'] as String? ?? 'lines',
    label: j['label'] as String? ?? '',
    lines: [for (final i in (j['lines'] as List?) ?? const []) (i as num).toInt()],
    change: _m(j['change']).cast<String, Object?>(),
    name: j['name'] as String?,
    say: j['say'] as String?,
    style: j['style'] is Map ? TranslationStyle.fromJson(_m(j['style'])) : null,
    character: j['character'] as String?,
  );
}

class AskRefusal {
  const AskRefusal(this.message, this.suggestion);

  final String message, suggestion;
}

/// `POST /v1/jobs/{id}/ask`: a proposal only; nothing is saved or run.
class AskAnswer {
  const AskAnswer({
    this.reply = '',
    this.proposal = const [],
    this.estimate,
    this.note = '',
    this.refused,
    this.provider,
    this.bestUnavailable,
    this.bestBusy = false,
  });

  final String reply, note;
  final List<AskItem> proposal;
  final RedubEstimate? estimate;
  final AskRefusal? refused;
  final String? provider;

  /// The best model did not answer: the same choice as a waiting job (continue with [LlmChoice.next]).
  final LlmChoice? bestUnavailable;

  /// The best model did not answer and there is no other model to offer.
  final bool bestBusy;

  factory AskAnswer.fromJson(Map<String, dynamic> j) => AskAnswer(
    reply: j['reply'] as String? ?? '',
    proposal: [for (final p in (j['proposal'] as List?) ?? const []) AskItem.fromJson(_m(p))],
    estimate: j['estimate'] is Map ? RedubEstimate.fromJson(_m(j['estimate'])) : null,
    note: j['note'] as String? ?? '',
    refused: j['refused'] is Map
        ? AskRefusal(_m(j['refused'])['message'] as String? ?? '', _m(j['refused'])['suggestion'] as String? ?? '')
        : null,
    provider: j['provider'] as String?,
    bestUnavailable: _m(j['best_unavailable'])['next'] is Map ? LlmChoice.fromJson(_m(j['best_unavailable'])) : null,
    bestBusy: j['best_unavailable'] is Map && _m(j['best_unavailable'])['next'] is! Map,
  );
}

/// One other voice of a character from the series library ("I don't like this voice").
class VoiceAlternative {
  const VoiceAlternative({required this.id, required this.clips, this.seconds = 0, this.episode = '', this.text = ''});

  final String id;
  final List<String> clips;
  final double seconds;
  final String episode, text;

  factory VoiceAlternative.fromJson(Map<String, dynamic> j) => VoiceAlternative(
    id: j['id'] as String,
    clips: [for (final c in (j['clips'] as List?) ?? const []) c as String],
    seconds: (j['seconds'] as num?)?.toDouble() ?? 0,
    episode: j['episode'] as String? ?? '',
    text: j['text'] as String? ?? '',
  );
}

class VoiceAlternatives {
  const VoiceAlternatives({required this.character, this.alternatives = const [], this.locked = false});

  final String character;
  final List<VoiceAlternative> alternatives;
  final bool locked;

  factory VoiceAlternatives.fromJson(Map<String, dynamic> j) => VoiceAlternatives(
    character: j['character'] as String? ?? '',
    alternatives: [for (final a in (j['alternatives'] as List?) ?? const []) VoiceAlternative.fromJson(_m(a))],
    locked: j['locked'] == true,
  );
}

/// v1.0.4: "Continuing with GPT-OSS 120B on Groq in 4:32" (null when the job only waits). At zero: "… now".
String? countdownText(LlmChoice? c, {DateTime? now}) {
  final at = c?.continueAt;
  if (c == null || at == null) return null;
  final left = at.difference(now ?? DateTime.now());
  final who = modelName(c.next.label);
  if (left.inSeconds <= 0) return 'Continuing with $who now';
  final m = left.inMinutes, s = left.inSeconds % 60;
  return 'Continuing with $who in $m:${s.toString().padLeft(2, '0')}';
}

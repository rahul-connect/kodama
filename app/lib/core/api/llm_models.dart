/// M7d: `GET /v1/llm`, `GET /v1/llm/local`, `GET /v1/health` (docs/API.md). Only documented fields.
library;

Map<String, dynamic> _m(Object? d) => (d as Map? ?? const {}).cast<String, dynamic>();

class LlmProvider {
  const LlmProvider({
    required this.id,
    required this.label,
    required this.description,
    this.site,
    required this.keyName,
    this.needsKey = true,
    this.hasKey = false,
    this.on = false,
    this.configured = false,
    this.model,
    this.defaultModel,
    this.free = false,
    this.limitsText,
    this.qualityNote,
    this.local = false,
    this.requestsToday = 0,
    this.outUntil,
    this.grade,
    this.gradeTested = false,
  });

  /// M7e: quality for writing the dub script: `best` · `good` · `basic` (null: unknown).
  final String? grade;
  final bool gradeTested;

  final String id;
  final String label;
  final String description;
  final String? site;
  final String keyName;
  final bool needsKey;
  final bool hasKey;
  final bool on;
  final bool configured;
  final String? model;
  final String? defaultModel;
  final bool free;
  final String? limitsText;
  final String? qualityNote;
  final bool local;
  final int requestsToday;

  /// Out of quota until this time (a long 429), else null.
  final DateTime? outUntil;

  bool get ready => on && configured;

  factory LlmProvider.fromJson(Map<String, dynamic> j) => LlmProvider(
    id: j['id'] as String? ?? '',
    label: j['label'] as String? ?? '',
    description: j['description'] as String? ?? '',
    site: j['site'] as String?,
    keyName: j['key_name'] as String? ?? j['id'] as String? ?? '',
    needsKey: j['needs_key'] as bool? ?? true,
    hasKey: j['has_key'] as bool? ?? false,
    on: j['on'] as bool? ?? false,
    configured: j['configured'] as bool? ?? false,
    model: j['model'] as String?,
    defaultModel: j['default_model'] as String?,
    free: j['free'] as bool? ?? false,
    limitsText: j['limits_text'] as String?,
    qualityNote: j['quality_note'] as String?,
    local: j['local'] as bool? ?? false,
    requestsToday: (j['requests_today'] as num?)?.toInt() ?? 0,
    outUntil: j['out_until'] is num
        ? DateTime.fromMillisecondsSinceEpoch(((j['out_until'] as num) * 1000).round())
        : null,
    grade: j['grade'] as String?,
    gradeTested: j['grade_tested'] as bool? ?? false,
  );
}

/// M7e: a grade in the app's words.
String gradeLabel(String? g) => switch (g) { 'best' => 'Best', 'good' => 'Good', 'basic' => 'Basic', _ => '' };

class LlmInfo {
  const LlmInfo({
    this.providers = const [],
    this.order = const [],
    this.ready = const [],
    this.customUrl,
    this.customModel,
    this.fallback = 'ask',
    this.askTimeoutMin = 5,
  });

  /// v1.0.4: "Ask me, then continue after N minutes" (1 · 5 · 15).
  final int askTimeoutMin;

  /// M7e "When the best model isn't available": `ask` · `wait` · `continue`.
  final String fallback;

  final List<LlmProvider> providers;
  final List<String> order;
  final List<String> ready;
  final String? customUrl;
  final String? customModel;

  bool get anyReady => ready.isNotEmpty;

  LlmProvider? byId(String id) => providers.where((p) => p.id == id).firstOrNull;

  factory LlmInfo.fromJson(Map<String, dynamic> j) => LlmInfo(
    providers: [for (final p in (j['providers'] as List?) ?? const []) LlmProvider.fromJson(_m(p))],
    order: [for (final o in (j['order'] as List?) ?? const []) '$o'],
    ready: [for (final o in (j['ready'] as List?) ?? const []) '$o'],
    customUrl: _m(j['custom'])['url'] as String?,
    customModel: _m(j['custom'])['model'] as String?,
    fallback: j['fallback'] as String? ?? 'ask',
    askTimeoutMin: (j['ask_timeout_min'] as num?)?.toInt() ?? 5,
  );
}

/// Ollama / LM Studio running on this computer.
class LocalServer {
  const LocalServer({required this.id, required this.name, required this.url, this.models = const []});

  final String id;
  final String name;
  final String url;
  final List<String> models;

  factory LocalServer.fromJson(Map<String, dynamic> j) => LocalServer(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    url: j['url'] as String? ?? '',
    models: [for (final m in (j['models'] as List?) ?? const []) '$m'],
  );
}

class HealthProblem {
  const HealthProblem({required this.id, required this.message, this.action = '', this.repair, this.minor = false});

  final String id;
  final String message;
  final String action;

  /// `runtime` (the app reinstalls its tools), `engine` (`POST /v1/repair`) or null (the user must act).
  final String? repair;
  final bool minor;

  factory HealthProblem.fromJson(Map<String, dynamic> j) => HealthProblem(
    id: j['id'] as String? ?? '',
    message: j['message'] as String? ?? '',
    action: j['action'] as String? ?? '',
    repair: j['repair'] as String?,
    minor: j['minor'] as bool? ?? false,
  );
}

class HealthInfo {
  const HealthInfo({this.ok = true, this.problems = const []});

  final bool ok;
  final List<HealthProblem> problems;

  List<HealthProblem> get blocking => [
    for (final p in problems)
      if (!p.minor) p,
  ];

  factory HealthInfo.fromJson(Map<String, dynamic> j) => HealthInfo(
    ok: j['ok'] as bool? ?? true,
    problems: [for (final p in (j['problems'] as List?) ?? const []) HealthProblem.fromJson(_m(p))],
  );
}

/// M7d `GET /v1/gpu/local` (also `local_gpu` in `GET /v1/system`): can this computer make the voices itself, and
/// its voice tools (download sizes for the explainer, progress while downloading).
class LocalGpu {
  const LocalGpu({
    this.ok = false,
    this.kind,
    this.experimental = false,
    this.name,
    this.memoryGb,
    this.reason,
    this.speed,
    this.state = 'not_installed',
    this.step,
    this.stepsDone = 0,
    this.steps = 0,
    this.error,
    this.downloadGb = 0,
    this.items = const [],
  });

  final bool ok;
  final String? kind; // cuda | mps
  final bool experimental;
  final String? name;
  final double? memoryGb;
  final String? reason;
  final String? speed;
  final String state; // not_installed | installing | ready | failed
  final String? step;
  final int stepsDone;
  final int steps;
  final String? error;
  final double downloadGb;
  final List<(String label, double gb)> items;

  bool get ready => state == 'ready';
  bool get installing => state == 'installing';

  factory LocalGpu.fromJson(Map<String, dynamic> j) => LocalGpu(
        ok: j['ok'] == true,
        kind: j['kind'] as String?,
        experimental: j['experimental'] == true,
        name: j['name'] as String?,
        memoryGb: (j['memory_gb'] as num?)?.toDouble(),
        reason: j['reason'] as String?,
        speed: j['speed'] as String?,
        state: j['state'] as String? ?? 'not_installed',
        step: j['step'] as String?,
        stepsDone: (j['steps_done'] as num?)?.toInt() ?? 0,
        steps: (j['steps'] as num?)?.toInt() ?? 0,
        error: j['error'] as String?,
        downloadGb: (j['download_gb'] as num?)?.toDouble() ?? 0,
        items: [
          for (final i in (j['items'] as List? ?? const []))
            ((i as Map)['label'] as String? ?? '', ((i['gb'] as num?) ?? 0).toDouble()),
        ],
      );
}

/// One language model's limits in the pre-flight (`llm_limits`).
class LlmLimit {
  const LlmLimit({required this.provider, required this.label, this.requestsPerDay, this.requestsLeft,
      this.tokensPerDay, this.tokensLeft, this.requestsPerMinute, this.tokensPerMinute, this.resetsAt});

  final String provider;
  final String label;
  final int? requestsPerDay, requestsLeft, tokensPerDay, tokensLeft, requestsPerMinute, tokensPerMinute;
  final DateTime? resetsAt;

  factory LlmLimit.fromJson(Map<String, dynamic> j) => LlmLimit(
        provider: j['provider'] as String? ?? '',
        label: j['label'] as String? ?? '',
        requestsPerDay: (j['requests_per_day'] as num?)?.toInt(),
        requestsLeft: (j['requests_left'] as num?)?.toInt(),
        tokensPerDay: (j['tokens_per_day'] as num?)?.toInt(),
        tokensLeft: (j['tokens_left'] as num?)?.toInt(),
        requestsPerMinute: (j['requests_per_minute'] as num?)?.toInt(),
        tokensPerMinute: (j['tokens_per_minute'] as num?)?.toInt(),
        resetsAt: unixTime(j['resets_at']),
      );
}

/// `GET /v1/jobs/{id}/preflight`: only the fields the app shows.
class Preflight {
  const Preflight({required this.summary, this.notes = const [], this.limitedBy, this.resumeAt, this.canDubMinutes,
      this.videoMinutes, this.llmLimits = const []});

  final String summary;
  final List<String> notes;
  final String? limitedBy; // gpu | llm | null
  final DateTime? resumeAt;
  final double? canDubMinutes;
  final double? videoMinutes;
  final List<LlmLimit> llmLimits;

  /// Not everything fits today (show the summary on the job).
  bool get limited => limitedBy != null;

  factory Preflight.fromJson(Map<String, dynamic> j) => Preflight(
        summary: j['summary'] as String? ?? '',
        notes: [for (final n in (j['notes'] as List? ?? const [])) n.toString()],
        limitedBy: j['limited_by'] as String?,
        resumeAt: unixTime(j['resume_at']),
        canDubMinutes: (j['can_dub_minutes'] as num?)?.toDouble(),
        videoMinutes: ((j['video_s'] as num?)?.toDouble() ?? 0) / 60,
        llmLimits: [for (final l in (j['llm_limits'] as List? ?? const [])) LlmLimit.fromJson(_m(l))],
      );
}

/// A unix time from the API (seconds) as a local DateTime.
DateTime? unixTime(Object? v) =>
    v is num ? DateTime.fromMillisecondsSinceEpoch((v * 1000).round()) : null;

/// "09:00", "tomorrow 09:00", "Monday 09:00", "1 Jan 09:00": when something continues, in the user's clock.
/// [whenText] in a sentence: "at 13:30", "tomorrow at 13:30", "on Monday 13:30".
String atWhen(DateTime at, {DateTime? now}) {
  final w = whenText(at, now: now);
  if (RegExp(r'^\d').hasMatch(w)) return 'at $w';
  return w.startsWith('tomorrow ') ? 'tomorrow at ${w.substring(9)}' : 'on $w';
}

String whenText(DateTime at, {DateTime? now}) {
  final n = now ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(at.hour)}:${two(at.minute)}';
  final days = DateTime(at.year, at.month, at.day).difference(DateTime(n.year, n.month, n.day)).inDays;
  if (days <= 0) return hm;
  if (days == 1) return 'tomorrow $hm';
  const wd = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
  const mo = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  if (days < 7) return '${wd[at.weekday - 1]} $hm';
  return '${at.day} ${mo[at.month - 1]} $hm';
}

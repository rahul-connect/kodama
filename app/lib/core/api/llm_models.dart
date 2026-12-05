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
  });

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
  );
}

class LlmInfo {
  const LlmInfo({
    this.providers = const [],
    this.order = const [],
    this.ready = const [],
    this.customUrl,
    this.customModel,
  });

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

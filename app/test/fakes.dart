import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';

import 'package:kodama/core/platform/hardware.dart';
import 'package:kodama/core/api/engine_api.dart';
import 'package:kodama/core/api/engine_events.dart';
import 'package:kodama/core/api/models.dart';
import 'package:kodama/core/platform/bookmarks.dart';
import 'package:kodama/core/platform/background.dart';
import 'package:kodama/core/platform/notify.dart';
import 'package:kodama/core/platform/desktop.dart';
import 'package:kodama/features/review/data/dub_player.dart';
import 'package:kodama/features/settings/data/keys_store.dart';
import 'package:flutter/widgets.dart';

Map<String, dynamic> jobJson(String id, String state,
        {bool running = false, Map<String, dynamic>? error, String? output, Map<String, dynamic>? progress,
        String file = '/videos/Episode 01.mkv', String created = '2026-12-03T10:00:00Z',
        Map<String, dynamic>? options, Map<String, dynamic>? eta, String gpu = 'colab'}) =>
    {
      'id': id,
      'state': state,
      'file': file,
      'clip_id': file.split('/').last.split('.').first,
      'gpu_provider': gpu,
      'options': options ?? {'full': true},
      'eta': ?eta,
      'running': running,
      'progress': progress ?? {},
      'error': error,
      'output': output,
      'created_at': created,
    };

/// The engine API in memory: records every call, answers like docs/API.md.
const m1Reason = 'This Mac has 8 GB of memory; making voices on a Mac needs Apple silicon with 16 GB or more, '
    'so a cloud GPU in your own account does it.';

/// `GET /v1/system` of a computer that can make voices itself ([kind]: cuda | mps).
Map<String, dynamic> capableSystem(String kind, {String state = 'not_installed'}) => {
      'os': kind == 'cuda' ? 'Windows 11' : 'macOS 15.6.1',
      'chip': kind == 'cuda' ? 'AMD Ryzen 7' : 'Apple M2 Pro',
      'ram_gb': kind == 'cuda' ? 32 : 16,
      'disk_free_gb': 200,
      'gpu': kind == 'cuda'
          ? {'kind': 'nvidia', 'name': 'NVIDIA GeForce RTX 4070', 'vram_gb': 12.0}
          : {'kind': 'apple', 'name': 'Apple M2 Pro'},
      'components': {'ffmpeg': '7.0'},
      'providers': {
        'gpu': [
          {'id': 'colab', 'status': 'ready', 'quota': '0.4 of 100 compute units used this month',
         'usage': {'used': 0.4, 'unit': 'compute units', 'per': 'month', 'limit': 100}},
          {'id': 'kaggle', 'status': 'unavailable', 'message': 'No Kaggle API token.'},
          {'id': 'manual', 'status': 'ready'},
          {'id': 'local', 'status': state == 'ready' ? 'ready' : 'unavailable', 'offered': true,
           'message': state == 'ready' ? 'Ready.' : 'The voice tools are not downloaded yet (about 13 GB).'},
        ],
      },
      'local_gpu': {
        'ok': true, 'kind': kind, 'experimental': kind == 'mps',
        'name': kind == 'cuda' ? 'NVIDIA GeForce RTX 4070' : 'Apple silicon', 'memory_gb': kind == 'cuda' ? 12 : 16,
        'speed': kind == 'cuda'
            ? 'About as fast as a Colab GPU, with no waiting and no quota.'
            : 'Experimental and slow: a dub takes several times longer than on Colab.',
        'state': state, 'steps': 5, 'download_gb': kind == 'cuda' ? 14.1 : 10.8,
        'items': [
          {'label': 'Python with PyTorch', 'gb': kind == 'cuda' ? 4.5 : 1.2},
          {'label': 'The voice tools (IndexTTS2, separator, speech recognition)', 'gb': 1.5},
          {'label': 'The voice model (IndexTTS2)', 'gb': 5.9},
          {'label': 'Separation and speech-recognition models (on the first dub)', 'gb': 2.2},
        ],
      },
    };

class FakeEngineApi implements EngineApi {
  FakeEngineApi(List<Map<String, dynamic>> jobs) {
    for (final j in jobs) {
      this.jobs[j['id'] as String] = j;
    }
  }

  final Map<String, Map<String, dynamic>> jobs = {};
  final List<String> calls = [];
  Map<String, dynamic>? lastCreate;
  ApiError? failCreate;
  int _n = 0;

  @override
  Future<List<Job>> listJobs() async {
    calls.add('list');
    return [for (final e in jobs.entries) Job.fromJson({...e.value, 'fixes_waiting': fixesWaiting(e.key)})];
  }

  @override
  Future<Job> getJob(String id) async {
    calls.add('get $id');
    final j = jobs[id];
    if (j == null) throw ApiError('job_not_found', 'There is no job $id.', '');
    return Job.fromJson(j);
  }

  @override
  Future<List<Job>> createJobs(List<String> files,
      {String? outputDir, JobOptions options = const JobOptions(), bool start = false}) async {
    calls.add('create');
    lastCreate = {'files': files, 'output_dir': outputDir, 'options': options.toJson(), 'start': start};
    creates.add(lastCreate!);
    if (failCreate != null) throw failCreate!;
    return [
      for (final f in files)
        Job.fromJson(jobs['j_new${_n++}'] = jobJson('j_new${_n - 1}', start ? 'preparing' : 'queued',
            file: f, running: start, created: '2026-12-03T12:00:0${_n}Z')),
    ];
  }

  @override
  Future<Job> action(String id, String action, {String? gpu}) async {
    calls.add('$action $id${gpu == null ? '' : ' $gpu'}');
    final j = jobs[id]!;
    if (action == 'move') {
      j['gpu_provider'] = gpu;
      j['move_to'] = null;
      return Job.fromJson(j);
    }
    j['state'] = switch (action) {
      'pause' => 'paused',
      'resume' || 'start' => 'preparing',
      'cancel' => 'failed',
      _ => j['state'],
    };
    j['running'] = action == 'resume' || action == 'start';
    if (action == 'cancel') {
      j['error'] = {'code': 'cancelled', 'message': 'You cancelled this job.', 'action': 'Start it again to retry.'};
    }
    return Job.fromJson(j);
  }

  @override
  Future<KeySources> putKeys(Map<String, String?> keys) async => _put(keys);

  KeySources _put(Map<String, String?> keys) {
    keysSeen.addAll(keys);
    return
      {for (final e in keysSeen.entries) e.key: e.value == null ? null : 'app'};
  }

  @override
  Future<KeySources> getKeys() async => {};

  @override
  Future<void> shutdown() async {}

  LifecycleSettings life = const LifecycleSettings();
  int pausedAll = 0;

  @override
  Future<List<String>> pauseAll() async {
    pausedAll++;
    final ids = <String>[];
    for (final e in jobs.entries) {
      if (Job.fromJson(e.value).keepsKodamaBusy) {
        ids.add(e.key);
        e.value
          ..['state'] = 'paused'
          ..['running'] = false
          ..remove('resume_reason')
          ..remove('resume_at');
      }
    }
    return ids;
  }

  @override
  Future<LifecycleSettings> lifecycle() async => life;

  @override
  Future<LifecycleSettings> setLifecycle({bool? resumeOnStart, bool? batteryPause}) async =>
      life = LifecycleSettings(
          resumeOnStart: resumeOnStart ?? life.resumeOnStart, batteryPause: batteryPause ?? life.batteryPause);

  // ---- M4b
  SystemInfo sys = SystemInfo.fromJson({
    'os': 'macOS 15.6.1',
    'chip': 'Apple M1',
    'ram_gb': 8,
    'disk_free_gb': 40,
    'gpu': {'kind': 'apple', 'name': 'Apple M1'},
    'components': {'ffmpeg': '7.0'},
    'providers': {
      'gpu': [
        {'id': 'colab', 'status': 'ready', 'quota': '0.4 of 100 compute units used this month',
         'usage': {'used': 0.4, 'unit': 'compute units', 'per': 'month', 'limit': 100}},
        {'id': 'kaggle', 'status': 'unavailable', 'message': 'No Kaggle API token.'},
        {'id': 'manual', 'status': 'ready', 'note': 'You run the notebook yourself; its GPU time is not tracked here.'},
        {'id': 'local', 'status': 'unavailable', 'offered': false, 'message': m1Reason},
      ],
    },
    'local_gpu': {'ok': false, 'memory_gb': 8, 'reason': m1Reason, 'state': 'not_installed', 'download_gb': 11.3},
  });
  Map<String, ProviderTest> tests = {};
  final List<String> signins = [];
  final Map<String, String?> keysSeen = {};
  List<StorageItem> store = const [
    StorageItem(id: 'gpu_downloads', label: 'GPU downloads', note: 'n', bytes: 76000000, canClean: true),
    StorageItem(id: 'dub_cache', label: 'Dub cache', note: 'kept', bytes: 800000000, canClean: false),
  ];
  List<String>? cleaned;

  @override
  Future<void> deleteJob(String id) async {
    calls.add('delete $id');
    jobs.remove(id);
  }

  /// Thumbnails by job id (the README screenshots use drawn scenes); none by default.
  final Map<String, Uint8List> thumbs = {};

  @override
  Future<Uint8List?> thumbnail(String id) async => thumbs[id];

  final Map<String, String> logs = {};

  @override
  Future<NotebookCopy> notebook() async {
    calls.add('notebook');
    return const NotebookCopy(
        path: '/Users/me/Library/Application Support/Kodama/notebook/Kodama GPU worker 1.0.0.ipynb',
        version: '1.0.0',
        colabUrl: 'https://colab.research.google.com/#create=true');
  }

  @override
  Future<Job> importResults(String id, String file) async {
    calls.add('results $id $file');
    if (!file.endsWith('_results.zip')) {
      throw const ApiError('results_invalid', 'job.zip is not a results zip.',
          'Use the <clip>_results.zip the notebook saved, not the job zip.');
    }
    final j = jobs[id]!
      ..['state'] = 'dubbing'
      ..['manual'] = null;
    return Job.fromJson(j);
  }

  @override
  Future<Job> locateOutput(String id, String file) async {
    calls.add('locate $id $file');
    final trash = file.contains('/.Trash/');
    final j = jobs[id]!
      ..['output'] = file
      ..['output_exists'] = !trash
      ..['output_state'] = trash ? 'deleted' : 'ok';
    return Job.fromJson(j);
  }

  @override
  Future<String> jobLog(String id) async {
    calls.add('log $id');
    return logs[id] ?? '';
  }

  @override
  Future<SystemInfo> system() async => sys;

  @override
  Future<ProviderTest> testProvider(String id) async {
    calls.add('test $id');
    return tests[id] ?? ProviderTest(id: id, ok: true, message: '$id works.');
  }

  @override
  Future<SignInState> colabSignIn({String? code}) async {
    signins.add(code ?? 'begin');
    if (code == null) return const SignInState('needs_code', url: 'https://accounts.google.com/o/x');
    if (code == 'good') colabAccount = 'me@example.com';
    return code == 'good'
        ? SignInState('signed_in', account: colabAccount)
        : const SignInState('failed', message: 'Bad code.', action: 'Again.');
  }

  /// Signed in to Colab as this account (null: signed out).
  String? colabAccount;

  @override
  Future<SignInState> colabSignInState() async =>
      colabAccount == null ? const SignInState('signed_out') : SignInState('signed_in', account: colabAccount);

  @override
  Future<void> colabSignOut() async {
    signins.add('signout');
    colabAccount = null;
  }

  @override
  Future<List<StorageItem>> storage() async => store;

  @override
  Future<int> cleanup(List<String> items) async {
    cleaned = items;
    return 76000000;
  }

  GpuSettings gpu = const GpuSettings(idleUnitsPer10Min: 0.3, envCache: {
    'kaggle': EnvCache(),
    'colab': EnvCache(
        available: false,
        status: 'unavailable',
        message: "Not available yet: keeping a copy on Google Drive needs Kodama's own Google sign-in (planned for version 2)."),
  });
  int warmups = 0;

  // ---- M7d: language models + self-check
  static const llmKinds = ['gemini', 'groq', 'openai', 'anthropic', 'openrouter', 'custom'];
  List<String> llmOrder = ['gemini', 'groq', 'openrouter', 'openai', 'anthropic', 'custom'];
  Set<String> llmConfigured = {'gemini'};
  String? customUrl;
  String? customModel;
  List<LocalServer> local = const [];
  HealthInfo healthInfo = const HealthInfo();
  final List<List<String>> repaired = [];

  Map<String, dynamic> _llmJson(String id) => {
        'id': id,
        'label': const {
          'gemini': 'Google Gemini',
          'groq': 'Groq',
          'openai': 'OpenAI',
          'anthropic': 'Anthropic Claude',
          'openrouter': 'OpenRouter',
          'custom': 'Your own model server',
        }[id],
        'description': 'About $id.',
        'site': id == 'custom' ? null : '$id.example',
        'key_name': id,
        'needs_key': id != 'custom',
        'has_key': llmConfigured.contains(id) && id != 'custom',
        'on': llmOrder.contains(id),
        'configured': llmConfigured.contains(id),
        'model': id == 'custom' ? customModel : null,
        'free': const {'gemini', 'groq', 'openrouter', 'custom'}.contains(id),
        'limits_text': id == 'gemini' ? 'Free tier: 10 requests a minute, 250 a day.' : null,
        'quality_note': id == 'custom' && (customUrl ?? '').contains('127.0.0.1') ? 'Small local models translate worse.' : null,
        'local': id == 'custom' && (customUrl ?? '').contains('127.0.0.1'),
        'requests_today': 0,
        'grade': const {'gemini': 'best', 'groq': 'good', 'custom': 'basic'}[id] ?? 'good',
        'grade_tested': id == 'gemini' || id == 'groq',
      };

  LlmInfo get _llm => LlmInfo.fromJson({
        'providers': [for (final id in [...llmOrder, ...llmKinds.where((k) => !llmOrder.contains(k))]) _llmJson(id)],
        'order': llmOrder,
        'ready': [for (final id in llmOrder) if (llmConfigured.contains(id)) id],
        'custom': {'url': customUrl, 'model': customModel},
        'fallback': llmFallback,
        'ask_timeout_min': llmAskTimeout,
      });

  // ---- M7e
  String llmFallback = 'ask';
  int llmAskTimeout = 5;
  Map<String, dynamic>? improveJson; // `improve` of /lines (null: nothing to offer)
  final List<String> improved = [];
  final Map<String, Map<String, String>> styles = {}; // series id -> style
  List<Map<String, dynamic>> styleRedubJson = []; // what PUT …/style answers in `redub`
  final List<List<String>> styleRedubs = [];
  Map<String, dynamic> explainJson = {'source': 'plain', 'explanation': 'The dub stopped.', 'steps': ['Press Try again.']};
  final List<String> explained = [];

  @override
  Future<Job> llmChoice(String id, String choice, {String? provider}) async {
    calls.add('llm-choice $id $choice${provider == null ? '' : ' $provider'}');
    final j = jobs[id]!;
    if (choice == 'wait') {
      j
        ..['resume_reason'] = 'llm_best'
        ..['llm_choice'] = null;
    } else {
      j
        ..['state'] = 'preparing'
        ..['resume_reason'] = null
        ..['resume_at'] = null
        ..['notice'] = null
        ..['llm_choice'] = null;
    }
    return Job.fromJson(j);
  }

  @override
  Future<ImproveOffer> improveOffer(String id) async => ImproveOffer.fromJson({
        ...?improveJson,
        'estimate': {'lines': improveJson?['count'] ?? 0, 'total_s': 420, 'setup_s': 300, 'summary': 'about 7 min'},
      });

  final List<String> revoiced = [];

  @override
  Future<RevoiceOffer> revoiceOffer(String id) async {
    final ids = [for (final l in lineJson) if (l['revoice'] == true) l['id'] as int];
    return RevoiceOffer.fromJson({
      'count': ids.length,
      'line_ids': ids,
      'estimate': ids.isEmpty ? null : {'lines': ids.length, 'total_s': 360, 'setup_s': 300, 'summary': 'about 6 min'},
    });
  }

  @override
  Future<Job> revoice(String id) async {
    revoiced.add(id);
    for (final l in lineJson) {
      l['revoice'] = false;
    }
    return redub(id, const []);
  }

  @override
  Future<Job> improve(String id) async {
    improved.add(id);
    improveJson = null;
    return redub(id, const []);
  }

  Map<String, dynamic> _style(String sid, String? name) => {
        'series': {'id': sid, 'name': name ?? 'Hajime no Ippo'},
        'style': styles[sid] ?? {'honorifics': 'drop', 'register': 'casual', 'language': 'mild'},
      };

  @override
  Future<StyleInfo> seriesStyle(String seriesId, {String? name}) async => StyleInfo.fromJson(_style(seriesId, name));

  @override
  Future<StyleInfo> setSeriesStyle(String seriesId, TranslationStyle style, {String? name}) async {
    calls.add('style $seriesId ${style.honorifics} ${style.register} ${style.language}');
    final changed = (styles[seriesId] ?? const {'honorifics': 'drop', 'register': 'casual', 'language': 'mild'})
            .toString() !=
        style.toJson().toString();
    styles[seriesId] = style.toJson();
    return StyleInfo.fromJson({..._style(seriesId, name), 'redub': changed ? styleRedubJson : const []});
  }

  @override
  Future<List<Job>> styleRedub(String seriesId, List<StyleRedub> jobs) async {
    styleRedubs.add([for (final j in jobs) j.job]);
    return [for (final j in jobs) await redub(j.job, j.lineIds)];
  }

  @override
  Future<Explained> explain(String id) async {
    explained.add(id);
    return Explained.fromJson(explainJson);
  }

  @override
  Future<LlmInfo> llm() async => _llm;

  @override
  Future<LlmInfo> setLlm({
    List<String>? order,
    Map<String, String?>? models,
    String? customUrl,
    String? customModel,
    String? fallback,
    int? askTimeoutMin,
  }) async {
    calls.add('set llm ${order?.join(',') ?? '-'}${fallback == null ? '' : ' fallback $fallback'}'
        '${askTimeoutMin == null ? '' : ' timeout $askTimeoutMin'}');
    if (fallback != null) llmFallback = fallback;
    if (askTimeoutMin != null) llmAskTimeout = askTimeoutMin;
    if (order != null) llmOrder = order;
    if (customUrl != null) this.customUrl = customUrl;
    if (customModel != null) this.customModel = customModel;
    if ((this.customUrl ?? '').isNotEmpty && (this.customModel ?? '').isNotEmpty) llmConfigured.add('custom');
    return _llm;
  }

  @override
  Future<List<LocalServer>> localLlms() async => local;

  @override
  Future<HealthInfo> health() async => healthInfo;

  @override
  Future<HealthInfo> repair(List<String> items) async {
    repaired.add(items);
    return healthInfo = const HealthInfo();
  }

  // ---- M7d part 2
  /// What `GET /v1/gpu/local` answers (null: from [sys]).
  LocalGpu? localGpuState;
  int installs = 0, removes = 0;

  @override
  Future<LocalGpu> localGpu() async => localGpuState ?? sys.localGpu ?? const LocalGpu();

  @override
  Future<LocalGpu> installLocalGpu() async {
    installs++;
    final l = await localGpu();
    return localGpuState = LocalGpu(ok: l.ok, kind: l.kind, experimental: l.experimental, name: l.name, memoryGb: l.memoryGb,
        speed: l.speed, state: 'installing', step: 'PyTorch', stepsDone: 1, steps: 5, downloadGb: l.downloadGb, items: l.items);
  }

  @override
  Future<LocalGpu> removeLocalGpu() async {
    removes++;
    final l = await localGpu();
    return localGpuState = LocalGpu(ok: l.ok, kind: l.kind, name: l.name, memoryGb: l.memoryGb, downloadGb: l.downloadGb, items: l.items);
  }

  final Map<String, Preflight> preflights = {};

  @override
  Future<Preflight> preflight(String id) async => preflights[id] ?? const Preflight(summary: 'Can dub all 1 min now.');

  @override
  Future<GpuSettings> gpuSettings() async => gpu;

  @override
  Future<GpuSettings> setGpuSettings({int? keepAfterMin, bool? warmupOnFix, String? colabPlan}) async {
    calls.add(colabPlan != null ? 'colab plan $colabPlan' : 'gpu settings ${keepAfterMin ?? '-'} ${warmupOnFix ?? '-'}');
    return gpu = GpuSettings(
        keepAfterMin: keepAfterMin ?? gpu.keepAfterMin,
        warmupOnFix: warmupOnFix ?? gpu.warmupOnFix,
        idleUnitsPer10Min: gpu.idleUnitsPer10Min,
        colabPlan: colabPlan ?? gpu.colabPlan,
        envCache: gpu.envCache);
  }

  GpuSettings _withCache(String p, EnvCache c) => gpu = GpuSettings(
      colabPlan: gpu.colabPlan,
      keepAfterMin: gpu.keepAfterMin,
      warmupOnFix: gpu.warmupOnFix,
      idleUnitsPer10Min: gpu.idleUnitsPer10Min,
      envCache: {...gpu.envCache, p: c});

  @override
  Future<GpuSettings> setEnvCache(String provider, bool on) async {
    calls.add('env cache $provider $on');
    final cur = gpu.envCache[provider] ?? const EnvCache();
    return _withCache(provider, EnvCache(status: on ? 'on' : 'off', bytes: cur.bytes, savedAt: cur.savedAt));
  }

  @override
  Future<GpuSettings> deleteEnvCache(String provider) async {
    calls.add('env cache $provider delete');
    return _withCache(provider, const EnvCache());
  }

  @override
  Future<String> warmup() async {
    warmups++;
    calls.add('warmup');
    return 'warming';
  }

  // ---- M5 review
  Map<String, dynamic>? mediaJson = demoMedia();
  List<Map<String, dynamic>> lineJson = demoLines();
  List<Map<String, dynamic>> nameJson = [
    {'name': 'Aoki', 'say': 'Aohki', 'set_by': 'auto', 'lines': [2]},
  ];
  final List<List<Map<String, Object?>>> patches = [];
  final List<Map<String, String?>> nameSets = [];
  final List<List<int>> estimates = [];
  final List<List<int>> redubs = [];

  @override
  Future<MediaInfo?> media(String id) async {
    calls.add('media $id');
    final m = mediaJson;
    if (m == null) return null;
    final partial = jobs[id]?['state'] == 'partial';
    return MediaInfo.fromJson({...m, 'partial': partial, 'dub_end_s': partial ? 40.0 : null});
  }

  /// `speakers` / `voices` of GET /lines (M5c).
  Map<String, dynamic>? speakersJson = {'source': 'subtitles', 'model': null, 'warning': null};
  List<Map<String, dynamic>> voicesJson = [];
  Map<String, dynamic>? voicesNoteJson;

  /// `series` / `characters` of GET /lines (the README screenshots use invented ones).
  Map<String, dynamic> linesSeries = {'id': 's_hajime-no-ippo', 'name': 'Hajime no Ippo'};
  List<String> charactersJson = ['Kamogawa', 'Ippo', 'Aoki'];

  LinesInfo _lines() => LinesInfo.fromJson({
        'dubbed': true,
        'evaluated': true,
        'series': linesSeries,
        'characters': charactersJson,
        'speakers': speakersJson,
        'voices': voicesJson,
        'voices_note': voicesNoteJson,
        'lines': lineJson,
        'improve': improveJson,
      });

  @override
  Future<LinesInfo> lines(String id) async => _lines();

  @override
  Future<LinesInfo> patchLines(String id, List<Map<String, Object?>> changes) async {
    patches.add(changes);
    for (final c in changes) {
      final l = lineJson.firstWhere((x) => x['id'] == c['id']);
      const takeKeys = {'new_take', 'stronger_emotion', 'emotion_from', 'more_room', 'lower_original'};
      for (final e in c.entries.where((e) => e.key != 'id')) {
        if (takeKeys.contains(e.key)) {
          l['take'] = {...((l['take'] as Map?) ?? const {}), e.key: e.value};
        } else {
          l[e.key] = e.value;
        }
      }
      // like the engine: a new name alone (`character`) is a label, nothing waits for a re-dub
      if (c.keys.any((k) => k != 'id' && k != 'character')) l['pending'] = true;
    }
    return _lines();
  }

  @override
  Future<List<NameInfo>> names(String id) async => [for (final n in nameJson) NameInfo.fromJson(n)];

  @override
  Future<List<NameInfo>> setNames(String id, Map<String, String?> say) async {
    nameSets.add(say);
    for (final e in say.entries) {
      final n = nameJson.firstWhere((x) => x['name'] == e.key);
      n['say'] = e.value ?? e.key;
      n['set_by'] = e.value == null ? 'auto' : 'you';
    }
    return names(id);
  }

  @override
  Future<RedubEstimate> redubEstimate(String id, List<int> lineIds) async {
    estimates.add(lineIds);
    return RedubEstimate(
        lines: lineIds.length,
        totalS: 540,
        setupS: 350,
        summary: 'About 9 min: GPU setup ~6 min, ${lineIds.length} lines ~2 min, finishing on this Mac ~1 min.');
  }

  // ---- M5b quick fixes
  final List<String> quick = [];
  Described described = const Described(
    fixes: [
      ProposedFix(line: 2, kind: 'wrong_emotion', change: {'new_take': true, 'stronger_emotion': true, 'emotion': 'excited'},
          why: 'Ippo should sound fired up.'),
      ProposedFix(line: 3, kind: 'keep_original', change: {'skip': true}, why: 'Keep the shout.'),
    ],
    names: [ProposedName(name: 'Aoki', say: 'Ah-oh-kee', lines: [2], why: 'The name was read wrong.')],
    note: 'Could not turn into a fix: the music.',
  );
  Map<int, List<Map<String, dynamic>>> versionJson = {
    2: [
      {'version': 1, 'at': 1764850000.0, 'dub_text': 'F-F-Four times.', 'character': 'Ippo', 'emotion': 'nervous',
       'skip': false, 'take': null, 'audio': true},
    ],
  };

  @override
  Future<List<VoiceMatch>> lineVoices(String id, int line) async {
    quick.add('voices $line');
    return const [VoiceMatch('Aoki', 0.74), VoiceMatch('Ippo', 0.41)];
  }

  @override
  Future<AdaptedLine> adaptLine(String id, int line, String mode) async {
    quick.add('adapt $line $mode');
    return AdaptedLine(line: line, dubText: mode == 'shorter' ? 'Short $line.' : 'Readapted $line.', words: '2-3 words');
  }

  @override
  Future<Described> describe(String id, String text, {double? atS}) async {
    quick.add('describe $text @${atS?.toStringAsFixed(1)}');
    return described;
  }

  /// M7e part 2: what Ask Kodama answers (the next one first), and what it was asked.
  List<Map<String, dynamic>> askJson = [];

  /// The engine's error for the next ask (every model failed: the real reasons).
  ApiError? askError;
  final List<Map<String, Object?>> asked = [];

  @override
  Future<AskAnswer> ask(String id, String text, {List<double>? range, double? atS, bool allowLower = false}) async {
    asked.add({'text': text, 'range': range, 'at_s': atS, 'allow_lower': allowLower});
    if (askError case final e?) throw e;
    if (askJson.isEmpty) return const AskAnswer(note: 'No change found in that.');
    return AskAnswer.fromJson(askJson.length > 1 ? askJson.removeAt(0) : askJson.first);
  }

  @override
  Future<List<LineVersion>> lineVersions(String id, int line) async =>
      [for (final v in versionJson[line] ?? const <Map<String, dynamic>>[]) LineVersion.fromJson(v)];

  @override
  Future<Uint8List> versionAudio(String id, int line, int version) async {
    quick.add('audio $line v$version');
    return Uint8List.fromList([82, 73, 70, 70]);
  }

  /// Dub quality: what POST /clarity answers (null: an error, e.g. no language model), and how often it was asked.
  Map<String, dynamic>? clarityJson = {'checked': 4, 'requests': 0, 'model': null, 'lines': <Object>[]};
  int clarityCalls = 0;

  @override
  Future<ClarityCheck> clarity(String id, {List<int>? lineIds}) async {
    clarityCalls++;
    calls.add('clarity $id');
    final j = clarityJson;
    if (j == null) throw const ApiError('llm_unavailable', 'No language model answered.', 'Try again later.');
    return ClarityCheck.fromJson(j);
  }

  /// Watch & review work as the engine keeps it (survives a new review screen; [engineRestart] keeps it too).
  final Map<String, Map<String, Object?>> reviewSaved = {};
  final List<Map<String, Object?>> reviewPuts = [];
  bool failReviewWork = false;

  @override
  Future<ReviewWork> reviewWork(String id) async {
    if (failReviewWork) throw const ApiError('internal_error', 'Something went wrong.', 'Try again.');
    return ReviewWork.fromJson(jsonDecode(jsonEncode(reviewSaved[id] ?? const {})) as Map<String, dynamic>);
  }

  @override
  Future<ReviewWork> saveReviewWork(String id, Map<String, Object?> work) async {
    calls.add('review $id ${work.keys.join(',')}');
    reviewPuts.add(work);
    final d = {...?reviewSaved[id], ...jsonDecode(jsonEncode(work)) as Map<String, Object?>};
    reviewSaved[id] = d;
    return ReviewWork.fromJson(d.cast());
  }

  int fixesWaiting(String id) =>
      ((reviewSaved[id]?['fixes'] as Map?)?.length ?? 0) + ((reviewSaved[id]?['names'] as Map?)?.length ?? 0);

  @override
  Future<LinesInfo> revertLine(String id, int line, int version) async {
    quick.add('revert $line v$version');
    final v = versionJson[line]!.firstWhere((x) => x['version'] == version);
    final l = lineJson.firstWhere((x) => x['id'] == line);
    l
      ..['dub_text'] = v['dub_text']
      ..['take'] = v['take']
      ..['pending'] = true;
    return _lines();
  }

  @override
  Future<Job> redub(String id, List<int> lineIds, {bool after = false}) async {
    redubs.add(lineIds);
    calls.add(after ? 'redub-after $id' : 'redub $id');
    final w = reviewSaved[id] ?? const <String, Object?>{};
    if (after) {
      reviewSaved[id] = {...w, 'queued': {'line_ids': lineIds}};
      final j = jobs[id]!..['fixes_queued'] = true;
      final f = (w['fixes'] as Map?)?.length ?? 0, n = (w['names'] as Map?)?.length ?? 0;
      j['fixes_waiting'] = f + n;
      return Job.fromJson(j);
    }
    final fixes = (w['fixes'] as Map?) ?? const {};
    reviewSaved[id] = {
      for (final k in ['marks', 'clarity_dismissed']) if (w[k] != null) k: w[k],
      'running': {'fixes': fixes, 'names': w['names'] ?? const {}, 'line_ids': lineIds},
    };
    final j = jobs[id]!
      ..['state'] = 'queued'
      ..['running'] = true
      ..['redub_fixes'] = fixes.length + ((w['names'] as Map?)?.length ?? 0)
      ..['fixes_waiting'] = 0
      ..['eta'] = {'percent': 0, 'eta_s': 540, 'stage': 'queued'};
    return Job.fromJson(j);
  }

  // ---- M6: series + voice library (in memory, shaped like docs/API.md)
  List<Map<String, dynamic>> seriesJson = [];
  Map<String, Map<String, dynamic>> libVoices = {}; // series id -> GET …/voices body
  Map<String, List<Map<String, dynamic>>> namesJson = {};
  Map<String, Map<String, dynamic>> guesses = {}; // file -> guess body
  Map<String, Map<String, dynamic>> sources = {}; // file -> POST /v1/source body

  /// M8b: the plan for the user's choice on the card ("file|track|lang|force" → body); default: [sources].
  Map<String, Map<String, dynamic>> replans = {};

  @override
  Future<SourceInfo> sourceInfo(String file, {int? audioTrack, String? language, bool force = false}) async {
    final choice = audioTrack != null || language != null || force;
    calls.add(choice ? 'source $file track=$audioTrack lang=$language force=$force' : 'source $file');
    final k = '$file|${audioTrack ?? ''}|${language ?? ''}|$force';
    return SourceInfo.fromJson((choice ? replans[k] : null) ?? sources[file] ?? sourceJson());
  }

  final List<Map<String, dynamic>> creates = [];

  /// `/v1/drafts`, as the engine keeps it (a new FakeEngineApi given the same list = an engine restart); files in
  /// [missingFiles] answer `exists: false`.
  List<Map<String, dynamic>> draftsJson = [];
  Set<String> missingFiles = {};
  int draftPuts = 0;

  List<VideoDraft> _draftsOut() => [
        for (final d in draftsJson) VideoDraft.fromJson({...d, 'exists': !missingFiles.contains(d['file'])})
      ];

  @override
  Future<List<VideoDraft>> drafts() async => _draftsOut();

  @override
  Future<List<VideoDraft>> putDrafts(List<VideoDraft> drafts) async {
    draftPuts++;
    draftsJson = [for (final d in drafts) d.toJson()];
    return _draftsOut();
  }

  /// `POST /v1/estimate`: 0.4 GPU min per video minute (whole videos: [videoSeconds], default 24 min), 0.03 units per
  /// GPU min; subtitles-only needs none. [estimateNote] is the language-model note.
  Map<String, double> videoSeconds = {};
  String? estimateNote;
  final List<List<EstimateRequest>> batchEstimates = [];

  @override
  Future<BatchEstimate> estimateVideos(List<EstimateRequest> videos, {String? gpu}) async {
    batchEstimates.add(videos);
    final rows = [
      for (final v in videos)
        VideoEstimate(
            file: v.file,
            gpuMinutes: v.subtitlesOnly ? 0 : (v.duration ?? videoSeconds[v.file] ?? 1440) / 60 * 0.4,
            colabUnits: v.subtitlesOnly ? null : (v.duration ?? videoSeconds[v.file] ?? 1440) / 60 * 0.4 * 0.03,
            videoS: v.duration ?? videoSeconds[v.file] ?? 1440),
    ];
    final g = rows.fold<double>(0, (a, r) => a + (r.gpuMinutes ?? 0));
    final u = rows.fold<double>(0, (a, r) => a + (r.colabUnits ?? 0));
    return BatchEstimate(
        videos: rows,
        text: g <= 0 ? 'No GPU needed · fits today\'s limit' : 'About ${g.round()} min GPU · ${u.toStringAsFixed(1)} Colab units · fits today\'s limit',
        fits: estimateNote == null,
        llmNote: estimateNote,
        colabUnits: u,
        unitsLimit: 100,
        unitsShare: u / 100,
        large: u > 10);
  }

  @override
  Future<Job> prepareAgain(String id) async {
    calls.add('prepare again $id');
    final j = jobs[id]!..['running'] = true;
    return Job.fromJson(j);
  }
  final List<Map<String, Object?>> voicePatches = [];
  final List<String> played = [];

  Map<String, dynamic> _series(String id) =>
      seriesJson.firstWhere((s) => s['id'] == id, orElse: () => throw ApiError('series_not_found', 'There is no series $id.', ''));

  @override
  Future<List<SeriesInfo>> listSeries() async {
    calls.add('series');
    return [for (final s in seriesJson) SeriesInfo.fromJson(s)];
  }

  @override
  Future<SeriesGuess> guessSeries(String file) async {
    calls.add('guess $file');
    final known = [for (final s in seriesJson) {'id': s['id'], 'name': s['name']}];
    return SeriesGuess.fromJson(guesses[file] ??
        (known.isEmpty
            ? {'series': {'id': 's_new', 'name': 'New Show'}, 'source': 'file name', 'new': true, 'from_file': 'New Show', 'known': known}
            : {'series': known.first, 'source': 'known', 'new': false, 'from_file': 'x', 'known': known}));
  }

  @override
  Future<SeriesInfo> setSeriesKeep(String id, bool keep) async {
    calls.add('keep $id $keep');
    final s = _series(id)..['keep'] = keep;
    s['expires_at'] = keep ? null : '2027-01-15T15:16:07Z';
    return SeriesInfo.fromJson(s);
  }

  @override
  Future<int> deleteSeries(String id) async {
    calls.add('delete series $id');
    final s = _series(id);
    final n = s['size_bytes'] as int;
    s.addAll({'size_bytes': 0, 'characters': 0, 'expires_at': null, 'last_used': null});
    libVoices[id] = {'series': {'id': id, 'name': s['name']}, 'characters': []};
    return n;
  }

  @override
  Future<SeriesVoices> seriesVoices(String id) async {
    calls.add('voices $id');
    return SeriesVoices.fromJson(libVoices[id] ?? {'series': {'id': id, 'name': _series(id)['name']}, 'characters': []});
  }

  @override
  Future<SeriesVoices> patchVoices(String id, Map<String, Object?> change) async {
    voicePatches.add(change);
    if (change['rename'] case final Map r) {
      // series-wide: every episode's lines show the new name (the engine maps the old one, now an alias)
      for (final l in lineJson) {
        if (l['character'] == r['from']) l['character'] = r['to'];
      }
      if (libVoices[id] == null && r['create'] == true) return SeriesVoices.fromJson({'series': {'id': id, 'name': id}, 'characters': <Object>[]});
    }
    final v = libVoices[id]!;
    final chars = (v['characters'] as List).cast<Map<String, dynamic>>();
    Map<String, dynamic> find(String n) => chars.firstWhere((c) => c['name'] == n);
    if (change['rename'] case final Map r) {
      final c = chars.where((c) => c['name'] == r['from']).firstOrNull;
      if (c != null) {
        c['aliases'] = [...(c['aliases'] as List), r['from']];
        c['name'] = r['to'];
      }
    } else if (change['merge'] case final Map m) {
      final a = find(m['from'] as String), b = find(m['into'] as String);
      chars.remove(a);
      b['clips'] = (b['clips'] as int) + (a['clips'] as int);
      b['aliases'] = [...(b['aliases'] as List), a['name']];
    } else if (change['reference'] case final Map r) {
      final c = find(r['character'] as String);
      final clips = (r['clips'] as List?)?.cast<String>();
      final cands = (c['candidates'] as List).cast<Map<String, dynamic>>();
      final pick = clips ?? [for (final x in cands.take(2)) x['id'] as String];
      for (final x in cands) {
        x['in_reference'] = pick.contains(x['id']);
      }
      final secs = cands.where((x) => pick.contains(x['id'])).fold<double>(0, (a, x) => a + (x['seconds'] as num));
      c['reference'] = {'clips': pick, 'seconds': secs, 'quality': secs >= 6 ? 'good' : secs >= 3 ? 'usable' : 'none', 'auto': clips == null};
      c['locked'] = clips != null;
    } else if (change['lock'] case final Map l) {
      final c = find(l['character'] as String);
      c['locked'] = l['locked'] == true;
      (c['reference'] as Map)['auto'] = l['locked'] != true;
    }
    return SeriesVoices.fromJson(v);
  }

  @override
  Future<Uint8List> voiceSample(String id, String character, {List<String>? clips}) async {
    played.add(clips == null ? 'sample $character' : 'sample $character ${clips.join(',')}');
    return Uint8List.fromList([1, 2, 3]);
  }

  /// M7e: other voices per character ("I don't like this voice").
  Map<String, List<Map<String, dynamic>>> alternativesJson = {};

  @override
  Future<VoiceAlternatives> voiceAlternatives(String id, String character) async {
    calls.add('alternatives $character');
    final c = ((libVoices[id]?['characters'] as List?) ?? const []).cast<Map<String, dynamic>>()
        .where((x) => x['name'] == character).firstOrNull;
    return VoiceAlternatives.fromJson(
        {'character': character, 'alternatives': alternativesJson[character] ?? const [], 'locked': c?['locked'] == true});
  }

  @override
  Future<Uint8List> clipAudio(String id, String clip) async {
    played.add('clip $clip');
    return Uint8List.fromList([4, 5, 6]);
  }

  @override
  Future<List<SeriesName>> seriesNames(String id) async =>
      [for (final n in namesJson[id] ?? const <Map<String, dynamic>>[]) SeriesName.fromJson(n)];

  @override
  Future<List<SeriesName>> setSeriesNames(String id, Map<String, String?> say) async {
    calls.add('series names $id ${say.entries.map((e) => '${e.key}=${e.value}').join(',')}');
    for (final n in namesJson[id] ?? const <Map<String, dynamic>>[]) {
      if (say.containsKey(n['name'])) {
        n['say'] = say[n['name']] ?? n['name'];
        n['set_by'] = say[n['name']] == null ? 'auto' : 'you';
      }
    }
    return seriesNames(id);
  }
}

/// A series with a voice library: Takamura good, Ippo usable, Itagaki without a reference.
FakeEngineApi voicesApi([FakeEngineApi? base]) {
  final api = base ?? FakeEngineApi([]);
  Map<String, dynamic> clip(String id, double s, String text, {bool inRef = false, double score = 0.9}) =>
      {'id': id, 'seconds': s, 'text': text, 'episode': 'Hajime_no_Ippo_sample_full', 'score': score, 'in_reference': inRef, 'full_rate': false};
  api.seriesJson = [
    {'id': 's_hajime-no-ippo', 'name': 'Hajime no Ippo', 'aliases': ['Hajime no Ippo New Challenger'], 'names': 3,
     'characters': 3, 'size_bytes': 7078730, 'last_used': '2026-12-04T10:00:00Z', 'keep': false,
     'expires_at': '2027-01-15T10:00:00Z'},
    {'id': 's_naruto', 'name': 'Naruto', 'aliases': [], 'names': 0, 'characters': 0, 'size_bytes': 0,
     'last_used': null, 'keep': false, 'expires_at': null},
  ];
  api.libVoices = {
    's_hajime-no-ippo': {
      'series': {'id': 's_hajime-no-ippo', 'name': 'Hajime no Ippo'},
      'characters': [
        {'name': 'Takamura', 'aliases': [], 'clips': 18, 'episodes': 1, 'seconds': 39.6,
         'reference': {'clips': ['c_t1', 'c_t2', 'c_t3'], 'seconds': 9.0, 'quality': 'good', 'auto': true}, 'warning': null,
         'candidates': [clip('c_t1', 3.1, 'Who did it?', inRef: true, score: 1.0), clip('c_t2', 3.0, 'Listen up.', inRef: true),
                        clip('c_t3', 2.9, 'Not bad.', inRef: true), clip('c_t4', 2.5, 'Again!', score: 0.7)]},
        {'name': 'Ippo', 'aliases': ['Makunouchi'], 'clips': 6, 'episodes': 2, 'seconds': 14.0,
         'reference': {'clips': ['c_i1', 'c_i2'], 'seconds': 4.4, 'quality': 'usable', 'auto': true}, 'warning': null,
         'candidates': [clip('c_i1', 2.3, 'Yes!', inRef: true), clip('c_i2', 2.1, 'I will.', inRef: true), clip('c_i3', 1.8, 'Okay.')]},
        {'name': 'Itagaki', 'aliases': [], 'clips': 1, 'episodes': 1, 'seconds': 1.7,
         'reference': {'clips': [], 'seconds': 0, 'quality': 'none', 'auto': true},
         'warning': 'no good voice reference yet: only 1.7 s of clean speech in 1 episode(s); its lines keep their own clip as the voice until more episodes are dubbed',
         'candidates': [clip('c_g1', 1.7, 'Eh?')]},
      ],
    },
  };
  api.namesJson = {
    's_hajime-no-ippo': [
      {'name': 'Aoki', 'say': 'Aohki', 'set_by': 'auto'},
      {'name': 'Ippo', 'say': 'Ippoh', 'set_by': 'auto'},
      {'name': 'Takamura', 'say': 'Takamura', 'set_by': 'auto'},
    ],
  };
  return api;
}

Map<String, dynamic> demoMedia() => {
      'file': '/Users/me/Movies/Kodama/Hajime_no_Ippo_sample [EN dub].mkv',
      'duration_s': 81.19,
      'line_offset_s': 1.2,
      'chapters': [
        {'title': 'Part 1', 'start_s': 0.0, 'end_s': 30.0},
        {'title': 'Part 2', 'start_s': 30.0, 'end_s': 81.19},
      ],
      'audio': [
        {'index': 0, 'language': 'eng', 'title': 'English (AI dub)', 'default': true, 'dub': true},
        {'index': 1, 'language': 'jpn', 'title': 'Japanese', 'default': false, 'dub': false},
      ],
      'subtitles': [
        {'index': 0, 'language': 'eng', 'title': 'English (AI dub)', 'default': true, 'dub': true},
        {'index': 1, 'language': 'eng', 'title': 'English', 'default': false, 'dub': false},
      ],
    };

List<Map<String, dynamic>> demoLines() => [
      {'id': 1, 'start': 0.85, 'end': 4.27, 'sub_text': 'How many title defenses have you fought as a Japan champion?',
       'dub_text': 'How many title defenses have you fought as a Japan champion?', 'character': 'Kamogawa',
       'emotion': 'stern', 'skip': false, 'flags': <String>[], 'hints': ['timing'], 'warnings': <String>[], 'heard': 'How many title defenses…'},
      {'id': 2, 'start': 5.1, 'end': 6.4, 'sub_text': 'F-F-Four times.', 'dub_text': 'F-F-Four times, Aoki.',
       'character': 'Ippo', 'emotion': 'nervous', 'skip': false,
       'flags': ['wrong_words', 'timing', 'weak_voice_match', 'voice_mismatch'], 'hints': ['inconsistent_voice'],
       'warnings': <String>[], 'heard': 'Four times, Erky.', 'versions': 1,
       'checks': ['wrong_words', 'timing'], 'retakes': 2,
       'suggested_fix': {'kind': 'redub_more_time', 'label': 'Re-dub with more time',
                         'fields': {'new_take': true, 'more_room': true}}},
      {'id': 3, 'start': 12.0, 'end': 14.5, 'sub_text': 'Now, choose one.', 'dub_text': 'Now, choose one.',
       'character': 'Kamogawa', 'emotion': 'calm', 'skip': false, 'flags': ['too_long'],
       'warnings': ['needs rewrite: too long'], 'heard': null, 'checks': ['too_long'],
       'suggested_fix': {'kind': 'redub_more_time', 'label': 'Re-dub with more time',
                         'fields': {'new_take': true, 'more_room': true}}},
      {'id': 4, 'start': 50.0, 'end': 52.0, 'sub_text': 'Ryuhei Sawamura?', 'dub_text': 'Sawamura…?',
       'character': 'Aoki', 'emotion': 'thoughtful', 'skip': false, 'flags': <String>[], 'warnings': <String>[],
       'heard': null},
    ];

class FakeEvents implements EngineEvents {
  final _c = StreamController<EngineEvent>.broadcast();

  void emit(Map<String, dynamic> e) => _c.add(EngineEvent.fromJson({'ts': 1.0, ...e}));

  @override
  Stream<EngineEvent> get stream => _c.stream;

  @override
  Stream<bool> get connected => const Stream.empty();

  @override
  void close() => _c.close();
}

class FakeDesktop extends Desktop {
  FakeDesktop({this.picked = const []});

  final List<String> picked;
  final List<String> calls = [];

  @override
  Future<void> showInFinder(String path) async => calls.add('finder $path');

  @override
  Future<void> open(String path) async => calls.add('open $path');

  @override
  Future<List<String>> pickVideos() async => picked;

  @override
  Future<String?> pickFolder({String? initial}) async => '/Users/me/Dubbed';

  String? dub = '/Users/me/Movies/Moved/Ep 1 [EN dub].mkv';

  @override
  Future<String?> pickDub() async => dub;

  String? results;

  @override
  Future<String?> pickResults() async => results;

  @override
  Future<void> openUrl(String url) async => calls.add('url $url');

  bool fullScreen = false;

  @override
  Future<bool> toggleFullScreen() async {
    calls.add('fullscreen');
    return fullScreen = !fullScreen;
  }

  @override
  Future<void> exitFullScreen() async {
    calls.add('exit fullscreen');
    fullScreen = false;
  }
}

/// The Keychain in memory.
class FakeKeysStore extends KeysStore {
  FakeKeysStore() : super(null);

  final Map<String, String?> values = {};

  @override
  Future<Map<String, String?>> readAll() async => {for (final n in KeysStore.names) n: values[n]};

  @override
  Future<void> write(String name, String? value) async =>
      (value ?? '').trim().isEmpty ? values.remove(name) : values[name] = value!.trim();

  bool deleted = false;

  @override
  Future<void> deleteAll() async {
    deleted = true;
    values.clear();
  }
}

/// A library with one job in each interesting state (screenshots, review tests).
FakeEngineApi demoApi() => FakeEngineApi([
      jobJson('j_run', 'dubbing', running: true, file: '/Users/me/Videos/Hajime_no_Ippo_sample.mkv',
          options: {'full': false, 'start': '13:30', 'duration': 80.0},
          eta: {'percent': 42, 'eta_s': 610, 'stage': 'dubbing'}, progress: {'chunk': 1, 'chunks': 3}),
      jobJson('j_pause', 'paused', file: '/Users/me/Videos/[Group] A very long series name that goes on - 07 (1080p).mkv',
          eta: {'percent': 63, 'eta_s': null, 'stage': 'dubbing'}),
      jobJson('j_fail', 'failed', file: '/Users/me/Videos/Episode 03.mkv', gpu: 'kaggle',
          error: {'code': 'gpu_account', 'message': 'Kaggle needs a phone-verified account.',
                  'action': 'Verify your phone at kaggle.com → Settings, then start again.'}),
      jobJson('j_done', 'done', file: '/Users/me/Videos/Hajime_no_Ippo_sample.mkv',
          options: {'full': false, 'start': '13:30', 'duration': 80.0},
          output: '/Users/me/Movies/Kodama/Hajime_no_Ippo_sample [EN dub].mkv'),
      jobJson('j_part', 'partial', file: '/Users/me/Videos/Episode 02.mkv',
          output: '/Users/me/Movies/Kodama/Episode 02 [EN dub] (partial).mkv'),
    ]);

/// The video player in memory: records every call; tests move the position by hand.
class FakePlayer implements DubPlayer {
  final List<String> calls = [];
  final _pos = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  Duration _at = Duration.zero;
  bool _isPlaying = false;

  void moveTo(Duration d) {
    _at = d;
    _pos.add(d);
  }

  @override
  Future<void> open(String file) async => calls.add('open $file');

  @override
  Future<void> play() async {
    calls.add('play');
    _isPlaying = true;
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    _isPlaying = false;
    _playing.add(false);
  }

  @override
  Future<void> seek(Duration to) async {
    calls.add('seek ${(to.inMilliseconds / 1000).toStringAsFixed(2)}');
    moveTo(to);
  }

  @override
  Future<void> setAudio(int index) async => calls.add('audio $index');

  @override
  Future<void> setSubtitles(int? index) async => calls.add('subs $index');

  @override
  Stream<Duration> get position => _pos.stream;

  @override
  Stream<bool> get playing => _playing.stream;

  @override
  Duration get positionNow => _at;

  @override
  bool get isPlaying => _isPlaying;

  @override
  Widget view() => const ColoredBox(key: Key('video'), color: Color(0xFF000000));

  @override
  Future<void> dispose() async => calls.add('dispose');
}

class FakeClipPlayer implements ClipPlayer {
  final List<int> played = [];

  @override
  Future<void> play(Uint8List wav) async => played.add(wav.length);

  @override
  Future<void> dispose() async {}
}


/// A `POST /v1/source` answer (default: Japanese audio with English subtitles).
Map<String, dynamic> sourceJson({
  String mode = 'subtitles',
  String summary = 'Japanese audio · English subtitles',
  String? note,
  bool canDub = true,
  bool canSubtitle = false,
  String? reason,
}) =>
    {
      'file': '/v/x.mkv', 'duration_s': 1420.0,
      'audio': [{'index': 1, 'language': mode == 'english' ? 'en' : 'ja', 'tag': null, 'detected': 'ja', 'title': null, 'default': true}],
      'subtitles': <Map<String, dynamic>>[],
      'plan': {'mode': mode, 'audio_track': 1, 'sub_track': null, 'language': 'ja', 'summary': summary, 'note': note,
               'can_dub': canDub, 'can_subtitle': canSubtitle, 'reason': reason},
    };

/// An Apple-silicon Mac that meets every minimum.
const fakeHardware = HardwareFacts(
    kind: ComputerKind.appleSilicon, osName: 'macOS', osVersion: '15.6.1', chip: 'Apple M1', ramGb: 8, freeDiskGb: 40);


/// M7d: system notifications in memory.
class FakeNotifications implements Notifications {
  FakeNotifications({this.state = 'unsupported', this.grant = true});

  String state;
  final bool grant;
  int requests = 0;
  final List<(String, String)> shown = [];

  @override
  Future<String> status() async => state;

  @override
  Future<bool> request() async {
    requests++;
    state = grant ? 'granted' : 'denied';
    return grant;
  }

  @override
  Future<void> show(String title, String body, {String? action}) async {
    shown.add((title, body));
    if (action != null) actions.add(action);
  }

  final List<String> actions = [];
  int bounces = 0;
  void Function(String action)? _onClick;

  @override
  Future<void> bounce() async => bounces++;

  @override
  void onClick(void Function(String action) f) => _onClick = f;

  /// The user clicks the notification with [action].
  void click(String action) => _onClick?.call(action);
}

/// M8b: macOS bookmarks of delivered dubs (no channel in tests). [moved]: where a bookmark finds the file now.
class FakeBookmarks implements Bookmarks {
  final Map<String, String> remembered = {};
  final Map<String, String> moved = {};

  @override
  Future<void> remember(String id, String path) async => remembered[id] = path;

  @override
  Future<String?> resolve(String id) async => moved[id] ?? remembered[id];

  @override
  Future<void> forget(String id) async {
    remembered.remove(id);
    moved.remove(id);
  }
}


/// M8c: the menu-bar / tray host in memory.
class FakeBackgroundHost implements BackgroundHost {
  bool keepOnClose = false;
  bool trayVisible = false;
  String title = '';
  List<String> lines = const [];
  bool canPause = false;
  bool windowVisible = true;
  void Function(String action)? handler;

  void tap(String action) => handler?.call(action);

  @override
  Future<void> setKeepOnClose(bool keep) async => keepOnClose = keep;

  @override
  Future<void> setTray({required bool visible, String title = '', List<String> lines = const [], bool canPause = false}) async {
    trayVisible = visible;
    this.title = title;
    this.lines = lines;
    this.canPause = canPause;
  }

  @override
  Future<void> showWindow() async => windowVisible = true;

  @override
  Future<void> hideWindow() async => windowVisible = false;

  String appearance = 'system';

  @override
  Future<void> setAppearance(String a) async => appearance = a;

  bool darkSurfaces = false;

  @override
  Future<void> setDarkSurfaces(bool dark) async => darkSurfaces = dark;

  @override
  void onAction(void Function(String action) handler) => this.handler = handler;
}

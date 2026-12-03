import 'dart:async';
import 'dart:typed_data';

import 'package:aidub_studio/core/api/engine_api.dart';
import 'package:aidub_studio/core/api/engine_events.dart';
import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/core/platform/desktop.dart';
import 'package:aidub_studio/features/settings/data/keys_store.dart';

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
    return jobs.values.map(Job.fromJson).toList();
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
    if (failCreate != null) throw failCreate!;
    return [
      for (final f in files)
        Job.fromJson(jobs['j_new${_n++}'] = jobJson('j_new${_n - 1}', start ? 'preparing' : 'queued',
            file: f, running: start, created: '2026-12-03T12:00:0${_n}Z')),
    ];
  }

  @override
  Future<Job> action(String id, String action, {String? gpu}) async {
    calls.add('$action $id');
    final j = jobs[id]!;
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
        {'id': 'colab', 'status': 'ready', 'quota': '0.4 of 100 compute units used this month'},
        {'id': 'kaggle', 'status': 'unavailable', 'message': 'No Kaggle API token.'},
        {'id': 'manual', 'status': 'ready'},
        {'id': 'local_nvidia', 'status': 'not_implemented'},
      ],
    },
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

  @override
  Future<Uint8List?> thumbnail(String id) async => null;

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
    return code == 'good' ? const SignInState('signed_in') : const SignInState('failed', message: 'Bad code.', action: 'Again.');
  }

  @override
  Future<List<StorageItem>> storage() async => store;

  @override
  Future<int> cleanup(List<String> items) async {
    cleaned = items;
    return 76000000;
  }
}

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

  @override
  Future<void> openUrl(String url) async => calls.add('url $url');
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
}

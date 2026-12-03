import 'dart:async';

import 'package:aidub_studio/core/api/engine_api.dart';
import 'package:aidub_studio/core/api/engine_events.dart';
import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/core/platform/desktop.dart';

Map<String, dynamic> jobJson(String id, String state,
        {bool running = false, Map<String, dynamic>? error, String? output, Map<String, dynamic>? progress,
        String file = '/videos/Episode 01.mkv', String created = '2026-12-03T10:00:00Z'}) =>
    {
      'id': id,
      'state': state,
      'file': file,
      'clip_id': file.split('/').last.split('.').first,
      'gpu_provider': 'colab',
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
  Future<KeySources> putKeys(Map<String, String?> keys) async =>
      {for (final e in keys.entries) e.key: e.value == null ? null : 'app'};

  @override
  Future<KeySources> getKeys() async => {};

  @override
  Future<void> shutdown() async {}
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
}

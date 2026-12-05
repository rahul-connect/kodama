import 'dart:async';
import 'dart:typed_data';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/api/engine_api.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/notify.dart';

part 'queue_controller.g.dart';

/// Live progress of a job from `progress` events (stage, chunk x/y, ETA, message).
class LiveProgress {
  const LiveProgress({this.stage, this.chunk, this.chunks, this.etaS, this.message});

  final String? stage;
  final int? chunk;
  final int? chunks;
  final double? etaS;
  final String? message;
}

class JobView {
  const JobView(this.job, {this.live, this.warning});

  final Job job;
  final LiveProgress? live;
  final String? warning;

  int? get chunk => live?.chunk ?? job.chunk;
  int? get chunks => live?.chunks ?? job.chunks;

  JobView copyWith({Job? job, LiveProgress? live, String? warning, bool clearLive = false}) =>
      JobView(job ?? this.job, live: clearLive ? null : (live ?? this.live), warning: warning ?? this.warning);
}

class QueueState {
  const QueueState({this.jobs = const [], this.connected = false, this.lastError});

  /// Newest first.
  final List<JobView> jobs;
  final bool connected;

  /// The last failed request (create, start, …), shown above the list.
  final ApiError? lastError;

  QueueState copyWith({List<JobView>? jobs, bool? connected, ApiError? lastError, bool clearError = false}) =>
      QueueState(
        jobs: jobs ?? this.jobs,
        connected: connected ?? this.connected,
        lastError: clearError ? null : (lastError ?? this.lastError),
      );
}

/// The library / queue: every job of the engine, kept live by the event stream.
@Riverpod(keepAlive: true)
class Queue extends _$Queue {
  StreamSubscription<EngineEvent>? _sub;
  Timer? _tick;

  EngineApi? get _api => ref.read(engineApiProvider);

  @override
  QueueState build() {
    final api = ref.watch(engineApiProvider);
    final events = ref.watch(engineEventsProvider);
    _sub?.cancel();
    _sub = events?.stream.listen(_onEvent);
    _tick?.cancel();
    // While something runs, re-read the list every few seconds: percent and time left move between events.
    _tick = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_previous?.jobs.any((v) => v.job.running) ?? false) refresh();
    });
    ref.onDispose(() {
      _sub?.cancel();
      _tick?.cancel();
    });
    if (api == null) return QueueState(jobs: _previous?.jobs ?? const [], connected: false);
    Future.microtask(refresh);
    return QueueState(jobs: _previous?.jobs ?? const [], connected: true);
  }

  QueueState? get _previous {
    try {
      return state;
    } catch (_) {
      return null;
    }
  }

  Future<void> refresh() async {
    final api = _api;
    if (api == null) return;
    try {
      final jobs = await api.listJobs();
      // unfinished jobs in the engine's run order (what runs next is higher up), the rest newest first
      jobs.sort((a, b) {
        final ra = a.runOrder, rb = b.runOrder;
        if (ra != null && rb != null) return ra.compareTo(rb);
        if (ra != null || rb != null) return ra != null ? -1 : 1;
        return (b.createdAt ?? '').compareTo(a.createdAt ?? '');
      });
      final old = {for (final v in state.jobs) v.job.id: v};
      state = state.copyWith(jobs: [
        for (final j in jobs) old[j.id]?.copyWith(job: j) ?? JobView(j),
      ]);
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
    }
  }

  Future<void> _refreshJob(String id) async {
    final api = _api;
    if (api == null) return;
    try {
      _put(await api.getJob(id));
    } on ApiError catch (e) {
      if (e.code == 'job_not_found') {
        state = state.copyWith(jobs: state.jobs.where((v) => v.job.id != id).toList());
      }
    }
  }

  /// A job the engine just returned elsewhere (e.g. a re-dub from the review screen).
  void put(Job j) => _put(j, clearLive: true);

  void _put(Job j, {bool clearLive = false}) {
    final i = state.jobs.indexWhere((v) => v.job.id == j.id);
    final list = [...state.jobs];
    if (i < 0) {
      list.insert(0, JobView(j));
    } else {
      list[i] = list[i].copyWith(job: j, clearLive: clearLive);
    }
    state = state.copyWith(jobs: list);
  }

  void _update(String id, JobView Function(JobView v) f) {
    final i = state.jobs.indexWhere((v) => v.job.id == id);
    if (i < 0) {
      _refreshJob(id); // a job created elsewhere (CLI, another client)
      return;
    }
    final list = [...state.jobs];
    list[i] = f(list[i]);
    state = state.copyWith(jobs: list);
  }

  void _onEvent(EngineEvent e) {
    final id = e.job;
    switch (e.type) {
      case 'hello':
        refresh(); // (re)connected: catch up on whatever happened meanwhile
      case 'progress' when id != null:
        _update(id, (v) => v.copyWith(
            live: LiveProgress(
                stage: e.stage,
                chunk: e.chunk ?? v.live?.chunk,
                chunks: e.chunks ?? v.live?.chunks,
                etaS: e.etaS,
                message: e.message ?? (e.stage == v.live?.stage ? v.live?.message : null))));
      case 'warning' when id != null:
        _update(id, (v) => v.copyWith(warning: e.message));
      case 'resumed' when id != null: // M7d: a quota reset: the job goes on by itself
        _refreshJob(id);
        ref.read(notificationsProvider).show('Kodama', e.message ?? 'A dub continues now.');
      case 'finished' when id != null:
        _refreshJob(id);
        final title = state.jobs.where((v) => v.job.id == id).firstOrNull?.job.title ?? 'Your video';
        ref.read(notificationsProvider).show(
            e.partial == true ? 'Partly dubbed' : 'Dub finished',
            e.partial == true ? '$title: what is done can be watched now.' : '$title is dubbed.');
      case 'state' || 'error' when id != null:
        _refreshJob(id);
      default:
        break;
    }
  }

  /// Create one job per file; `start` = dub at once (the normal two-click case).
  Future<bool> addFiles(List<String> files, {String? outputDir, JobOptions options = const JobOptions(), bool start = true}) async {
    final api = _api;
    if (api == null || files.isEmpty) return false;
    try {
      final jobs = await api.createJobs(files, outputDir: outputDir, options: options, start: start);
      for (final j in jobs.reversed) {
        _put(j);
      }
      state = state.copyWith(clearError: true);
      return true;
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
      return false;
    }
  }

  Future<void> act(String id, String action, {String? gpu}) async {
    final api = _api;
    if (api == null) return;
    try {
      _put(await api.action(id, action, gpu: gpu), clearLive: action == 'start' || action == 'cancel' || action == 'move');
      state = state.copyWith(clearError: true);
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
      _refreshJob(id);
    }
  }

  void dismissError() => state = state.copyWith(clearError: true);

  /// "Locate file…": the job's dubbed video is now at [file] (`POST /v1/jobs/{id}/output`).
  Future<void> locate(String id, String file) async {
    final api = _api;
    if (api == null) return;
    try {
      _put(await api.locateOutput(id, file));
      state = state.copyWith(clearError: true);
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
    }
  }

  /// Remove a job from the list (its dubbed video stays).
  Future<void> remove(String id) async {
    final api = _api;
    if (api == null) return;
    try {
      await api.deleteJob(id);
      state = state.copyWith(jobs: state.jobs.where((v) => v.job.id != id).toList(), clearError: true);
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
    }
  }

  /// Remove every finished job (done, partly dubbed, failed) from the list.
  Future<void> clearFinished() async {
    for (final v in state.jobs.where((v) => v.job.isFinished && !v.job.running).toList()) {
      await remove(v.job.id);
    }
  }
}

/// The job's video frame (engine-made JPEG), cached for the session.
@Riverpod(keepAlive: true)
Future<Uint8List?> thumbnail(Ref ref, String jobId) async {
  final api = ref.watch(engineApiProvider);
  return api?.thumbnail(jobId);
}

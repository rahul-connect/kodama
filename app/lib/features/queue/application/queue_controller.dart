import 'dart:async';
import 'dart:typed_data';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/api/engine_api.dart';
import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/bookmarks.dart';
import '../../../core/platform/desktop.dart';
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
  const JobView(this.job, {this.live, this.warning, this.warningCode});

  final Job job;
  final LiveProgress? live;
  final String? warning;

  /// The `warning` event's code: a wait (`wait_internet`, `wait_disk`, `quota_wait`, `llm_choice`, …) ends with it.
  final String? warningCode;

  /// Warning codes that say the job waits for something: they go as soon as the job no longer waits.
  static bool isWait(String? code) =>
      code != null &&
      (code.startsWith('wait_') || const {'quota_wait', 'llm_choice', 'llm_best', 'interrupted'}.contains(code));

  /// True while the job is still in `s` (a state event for another state ends its warning).
  bool state(String s) => job.state == JobState.parse(s);

  int? get chunk => live?.chunk ?? job.chunk;
  int? get chunks => live?.chunks ?? job.chunks;

  JobView copyWith(
          {Job? job, LiveProgress? live, String? warning, String? warningCode, bool clearLive = false, bool clearWarning = false}) =>
      JobView(job ?? this.job,
          live: clearLive ? null : (live ?? this.live),
          warning: clearWarning ? null : (warning ?? this.warning),
          warningCode: clearWarning ? null : (warningCode ?? this.warningCode));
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
/// `resumed` reasons that ended a wait on this computer: no notification (the warning just goes away).
const quietResumes = {'disk', 'internet', 'battery', 'restart'};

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
        for (final j in jobs) old[j.id] == null ? JobView(j) : _merge(old[j.id]!, j),
      ]);
      unawaited(_follow(jobs));
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
    }
  }

  final _remembered = <String, String>{};
  final _followed = <String>{};

  /// M8b: remember every delivered dub (a macOS bookmark); a dub that is no longer where it was is looked up
  /// through its bookmark and handed to the engine (`POST /output`): moved or renamed → found again; in the
  /// Trash → the engine says "deleted". Only a dub the bookmark cannot find stays "missing" (Locate file…).
  Future<void> _follow(List<Job> jobs) async {
    final api = _api;
    if (api == null) return;
    final marks = ref.read(bookmarksProvider);
    for (final j in jobs) {
      final out = j.output;
      if (out == null || j.running || !(j.state == JobState.done || j.state == JobState.partial)) continue;
      if (j.outputState == 'ok' && _remembered[j.id] != out) {
        _remembered[j.id] = out;
        await marks.remember(j.id, out);
      } else if (j.outputState == 'missing' && _followed.add(j.id)) {
        final now = await marks.resolve(j.id);
        if (now == null || now == out) continue;
        try {
          final moved = await api.locateOutput(j.id, now);
          _put(moved);
          if (moved.outputState == 'ok') {
            _remembered[j.id] = now;
            await marks.remember(j.id, now);
          }
        } on ApiError {
          // the file there is not this dub after all: Locate file… stays
        }
      }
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

  /// The best-model question was answered: its orange warning goes at once (card, Watch & review, banners).
  void answered(Job j) => _put(j, clearLive: true, clearWarning: true);

  void _put(Job j, {bool clearLive = false, bool clearWarning = false}) {
    final i = state.jobs.indexWhere((v) => v.job.id == j.id);
    final list = [...state.jobs];
    if (i < 0) {
      list.insert(0, JobView(j));
    } else {
      list[i] = _merge(list[i], j, clearLive: clearLive, clearWarning: clearWarning);
    }
    state = state.copyWith(jobs: list);
  }

  /// A fresh copy of the job (event, action or the 5 s re-read). Every pause / wait warning belongs to the state it
  /// was said in: when that state ends, so does the warning (card, Watch & review, menu-bar menu all read it from
  /// here); a wait warning also goes once the job no longer waits (online again during a GPU run: same state).
  static JobView _merge(JobView v, Job j, {bool clearLive = false, bool clearWarning = false}) {
    final old = v.job;
    final waitOver = JobView.isWait(v.warningCode) &&
        j.resumeReason == null &&
        j.state != JobState.paused &&
        j.notice?.message != v.warning;
    final over = old.state != j.state || old.resumeReason != j.resumeReason || waitOver;
    return v.copyWith(job: j, clearLive: clearLive, clearWarning: clearWarning || over);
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
        _update(id, (v) => v.copyWith(warning: e.message, warningCode: e.code ?? ''));
      case 'resumed' when id != null: // M7d: a quota reset: the job goes on by itself
        _update(id, (v) => v.copyWith(clearWarning: true));
        _refreshJob(id);
        // a wait on this computer that ended by itself (space, internet, battery, restart) needs no word
        if (!quietResumes.contains(e.reason)) {
          ref.read(notificationsProvider).show('Kodama', e.message ?? 'A dub continues now.');
        }
      case 'finished' when id != null:
        _refreshJob(id);
        final title = state.jobs.where((v) => v.job.id == id).firstOrNull?.job.title ?? 'Your video';
        ref.read(notificationsProvider).show(
            e.partial == true ? 'Partly dubbed' : 'Dub finished',
            e.partial == true ? '$title: what is done can be watched now.' : '$title is dubbed.');
      case 'error' when id != null && e.error != null && e.error!.code != 'cancelled':
        _refreshJob(id); // M8c: a failure is worth a notification (the window may be closed)
        final title = state.jobs.where((v) => v.job.id == id).firstOrNull?.job.title ?? 'Your video';
        ref.read(notificationsProvider).show('Dub stopped', '$title: ${e.error!.message}');
      case 'state' || 'error' when id != null:
        if (e.state != null) _update(id, (v) => v.state(e.state!) ? v : v.copyWith(clearWarning: true));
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

  /// M8b manual GPU "Open the notebook": a fresh copy of this version's notebook, shown in Finder, and Colab opened
  /// to upload it. Never a stored old copy (the engine writes it anew each time).
  Future<void> openNotebook(Desktop desktop) async {
    final api = _api;
    if (api == null) return;
    try {
      final nb = await api.notebook();
      await desktop.showInFinder(nb.path);
      await desktop.openUrl(nb.colabUrl);
      state = state.copyWith(clearError: true);
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
    }
  }

  /// M8b manual GPU "Bring back results…" (`POST /v1/jobs/{id}/results`).
  Future<void> importResults(String id, String file) async {
    final api = _api;
    if (api == null) return;
    try {
      _put(await api.importResults(id, file));
      state = state.copyWith(clearError: true);
    } on ApiError catch (e) {
      state = state.copyWith(lastError: e);
    }
  }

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

  /// M8b: a dub found again whose dub cache was cleared: prepare it again (`POST /v1/jobs/{id}/prepare`).
  Future<void> prepareAgain(String id) async {
    final api = _api;
    if (api == null) return;
    try {
      _put(await api.prepareAgain(id));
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
      unawaited(ref.read(bookmarksProvider).forget(id));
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

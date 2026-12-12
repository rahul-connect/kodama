/// Data shapes of the engine API (docs/API.md v1). Plain immutable classes parsed by hand:
/// the app reads only the fields documented there and ignores the rest.
library;

export 'llm_models.dart';
export 'm7e_models.dart';

import '../platform/words.dart';
import 'llm_models.dart' show LocalGpu, unixTime;
import 'm7e_models.dart' show LlmChoice;

export 'review_models.dart';
export 'series_models.dart';
export 'source_models.dart';

/// `{"error": {"code", "message", "action", "details"?}}`: every engine error, in a response or an event.
class ApiError implements Exception {
  const ApiError(this.code, this.message, this.action, [this.details]);

  final String code;
  final String message;
  final String action;

  /// M8b: the technical words (no secrets, folders or job ids), shown only behind "Details".
  final String? details;

  factory ApiError.fromJson(Map<String, dynamic> j) => ApiError(
        j['code'] as String? ?? 'unknown',
        j['message'] as String? ?? 'Unknown error.',
        j['action'] as String? ?? '',
        (j['details'] as String?)?.trim().isEmpty ?? true ? null : (j['details'] as String).trim(),
      );

  @override
  String toString() => '$code: $message';
}

/// Job states (docs/API.md "Job states").
enum JobState {
  queued,
  preparing,
  waitingGpu,
  dubbing,
  assembling,
  evaluating,
  done,
  paused,
  failed,
  partial,
  unknown;

  static JobState parse(String? s) => switch (s) {
        'queued' => queued,
        'preparing' => preparing,
        'waiting_gpu' => waitingGpu,
        'dubbing' => dubbing,
        'assembling' => assembling,
        'evaluating' => evaluating,
        'done' => done,
        'paused' => paused,
        'failed' => failed,
        'partial' => partial,
        _ => unknown,
      };

  String get label => switch (this) {
        queued => 'Queued',
        preparing => 'Preparing the script',
        waitingGpu => 'Waiting for the GPU',
        dubbing => 'Dubbing voices',
        assembling => 'Assembling the video',
        evaluating => 'Checking quality',
        done => 'Done',
        paused => 'Paused',
        failed => 'Failed',
        partial => 'Partly dubbed',
        unknown => 'Unknown',
      };

  /// Pause and cancel are allowed from these (the job is not finished).
  bool get isActive => const {queued, preparing, waitingGpu, dubbing, assembling, evaluating}.contains(this);
}

/// `job.redub_stopped`: "Re-dub of 6 fixes stopped · Resume".
class RedubStopped {
  const RedubStopped({this.fixes = 0, this.cancelled = false, this.error});

  final int fixes;
  final bool cancelled;
  final ApiError? error;

  String get text => 'Re-dub of $fixes fix${fixes == 1 ? '' : 'es'} stopped';

  factory RedubStopped.fromJson(Map<String, dynamic> j) => RedubStopped(
        fixes: (j['fixes'] as num?)?.toInt() ?? 0,
        cancelled: j['cancelled'] as bool? ?? false,
        error: j['error'] is Map ? ApiError.fromJson((j['error'] as Map).cast<String, dynamic>()) : null,
      );
}

class Job {
  const Job({
    required this.id,
    required this.state,
    required this.file,
    required this.running,
    this.clipId,
    this.gpuProvider,
    this.error,
    this.output,
    this.outputDir,
    this.chunk,
    this.chunks,
    this.stage,
    this.createdAt,
    this.start,
    this.duration,
    this.full = true,
    this.percent,
    this.etaS,
    this.fetchedAt,
    this.waiting = false,
    this.notice,
    this.moveTo,
    this.source,
    this.subtitlesOnly = false,
    this.queue,
    this.runOrder,
    this.resumeAt,
    this.resumeReason,
    this.outputExists,
    this.outputState,
    this.activity,
    this.manual,
    this.llmChoice,
    this.fixesWaiting = 0,
    this.redubFixes,
    this.fixesQueued = false,
    this.redubStopped,
    this.diskNeedGb,
  });

  /// A re-dub of fixes that failed or was cancelled; the finished dub stays (Done, Watch & review, Resume).
  final RedubStopped? redubStopped;

  /// Paused for disk space: about how many GB more it needs to go on.
  final int? diskNeedGb;

  /// While a re-dub of Watch & review fixes runs: how many fixes it applies (null otherwise).
  final int? redubFixes;

  /// The next batch of fixes waits for that re-dub ("Apply when this finishes").
  final bool fixesQueued;

  /// A re-dub of fixes on a finished dub is running (the Library keeps Watch & review).
  bool get redubbing => redubFixes != null && (state.isActive || state == JobState.paused);

  /// "Re-dubbing 6 fixes · 2 more waiting".
  String get redubText {
    final n = redubFixes ?? 0;
    return [
      'Re-dubbing $n fix${n == 1 ? '' : 'es'}',
      if (fixesWaiting > 0) '$fixesWaiting more waiting',
    ].join(' · ');
  }

  /// The best language model isn't available and the job waits for the user's choice.
  bool get needsChoice => llmChoice != null && state == JobState.paused;

  /// Watch & review fixes saved in the engine, not applied yet ("3 fixes waiting" on the Library card).
  final int fixesWaiting;

  /// M7e: the best language model isn't available; the user chooses how to go on (null otherwise).
  final LlmChoice? llmChoice;

  /// M8c: what the job moves right now ("Uploading part 2 of 9"); null when nothing.
  final JobActivity? activity;

  /// M8c: a paused job that continues by itself when the internet / disk space / battery is back.
  bool get waitsForComputer =>
      state == JobState.paused && const {'internet', 'disk', 'battery'}.contains(resumeReason);

  /// M8c: a job Kodama is working on or will continue by itself (closing the window keeps Kodama running for it).
  bool get keepsKodamaBusy =>
      const {JobState.preparing, JobState.waitingGpu, JobState.dubbing, JobState.assembling, JobState.evaluating}
          .contains(state) ||
      (state == JobState.queued && running) ||
      (state == JobState.paused && (resumeAt != null || waitsForComputer));

  /// M8b: `ok` | `deleted` (in the Trash or gone for good: "Video deleted", Remove) | `missing` (cannot be found:
  /// "Locate file…"); null when there is nothing to check. ("moved" is followed by the engine and the app.)
  final String? outputState;

  /// M8b: a manual job waiting for its results: where its job zip is (null for every other job).
  final ManualRun? manual;

  /// The dub was deleted (in the Trash, or removed): only Remove makes sense.
  bool get outputDeleted => outputState == 'deleted';

  /// M7d fixes: false when a finished job's video was moved or deleted later ("Show log" / "Locate file…");
  /// null when there is nothing to check.
  final bool? outputExists;

  /// The dub of a done/partial job is gone from where the job says it is.
  bool get outputMissing => outputExists == false || (state == JobState.done && !subtitlesOnly && output == null);

  /// M7d: the job waits for a quota reset and continues by itself at this time (null: nothing waits).
  final DateTime? resumeAt;

  /// `llm` | `gpu` (with [resumeAt]); M8c `internet` | `disk` | `battery` | `restart` (docs/API.md).
  final String? resumeReason;

  /// M6c: the job's place in the line for the shared Colab session ("Next on Colab", "2nd in queue"); null when
  /// nobody is ahead of it.
  final JobQueue? queue;

  /// The order the engine works through unfinished jobs (0 first); null for finished jobs.
  final int? runOrder;

  /// M6b: only an English subtitle track is made (no dub, no GPU).
  final bool subtitlesOnly;

  /// The engine says the job waits for a GPU (any provider: allocation, a queue, Colab busy, setup).
  final bool waiting;

  /// One short line about where/how the job runs; the long provider text is [JobNotice.details].
  final JobNotice? notice;

  /// "colab": offer "Move to Colab" (the job waited long in the Kaggle queue and Colab is free).
  final String? moveTo;

  /// What the English script was made from (after preparing).
  final JobSource? source;

  /// Waiting for a GPU: show "Waiting", no percent, no bar.
  bool get isWaiting => waiting || state == JobState.waitingGpu;

  /// The stage in words ("Waiting for the GPU" while waiting, whatever the state).
  String get statusLabel => redubFixes != null && state.isActive
      ? redubText
      : queue != null && state == JobState.waitingGpu
      ? queue!.text
      : isWaiting
          ? JobState.waitingGpu.label
          : state.label;

  final String id;
  final JobState state;
  final String file;
  final bool running;
  final String? clipId;
  final String? gpuProvider;
  final ApiError? error;
  final String? output;
  final String? outputDir;
  final int? chunk;
  final int? chunks;
  final String? stage;
  final String? createdAt;

  /// The clip, when the job is not the whole video (`options.start` / `options.duration`).
  final String? start;
  final double? duration;
  final bool full;

  /// `eta`: overall percent (0–100) and seconds left (null: unknown), as of [fetchedAt].
  final int? percent;

  /// The percent to show: none while waiting for the GPU (allocation and setup), where an overall percent
  /// would read like dubbing progress.
  int? get progressPercent => isWaiting || state == JobState.queued ? null : percent;
  final double? etaS;
  final DateTime? fetchedAt;

  factory Job.fromJson(Map<String, dynamic> j) {
    final progress = (j['progress'] as Map?)?.cast<String, dynamic>() ?? const {};
    final remote = (progress['remote'] as Map?)?.cast<String, dynamic>() ?? const {};
    final err = j['error'];
    final o = (j['options'] as Map?)?.cast<String, dynamic>() ?? const {};
    final eta = (j['eta'] as Map?)?.cast<String, dynamic>() ?? const {};
    return Job(
      start: o['start']?.toString(),
      duration: (o['duration'] as num?)?.toDouble(),
      full: o['full'] as bool? ?? (o['start'] == null),
      percent: (eta['percent'] as num?)?.toInt(),
      etaS: (eta['eta_s'] as num?)?.toDouble(),
      fetchedAt: DateTime.now(),
      id: j['id'] as String,
      state: JobState.parse(j['state'] as String?),
      file: j['file'] as String? ?? '',
      running: j['running'] as bool? ?? false,
      clipId: j['clip_id'] as String?,
      gpuProvider: j['gpu_provider'] as String?,
      error: err is Map ? ApiError.fromJson(err.cast<String, dynamic>()) : null,
      output: j['output'] as String?,
      outputDir: j['output_dir'] as String?,
      chunk: (progress['chunk'] ?? remote['chunk']) as int?,
      chunks: (progress['chunks'] ?? remote['chunks']) as int?,
      stage: progress['stage'] as String?,
      createdAt: j['created_at'] as String?,
      waiting: j['waiting'] == true,
      notice: j['notice'] is Map ? JobNotice.fromJson((j['notice'] as Map).cast<String, dynamic>()) : null,
      moveTo: j['move_to'] as String?,
      source: j['source'] is Map ? JobSource.fromJson((j['source'] as Map).cast<String, dynamic>()) : null,
      subtitlesOnly: o['mode'] == 'subtitles',
      queue: j['queue'] is Map ? JobQueue.fromJson((j['queue'] as Map).cast<String, dynamic>()) : null,
      runOrder: (j['run_order'] as num?)?.toInt(),
      resumeAt: unixTime(j['resume_at']),
      resumeReason: j['resume_reason'] as String?,
      outputExists: j['output_exists'] as bool?,
      outputState: j['output_state'] as String?,
      activity: j['activity'] is Map ? JobActivity.fromJson((j['activity'] as Map).cast<String, dynamic>()) : null,
      manual: j['manual'] is Map ? ManualRun.fromJson((j['manual'] as Map).cast<String, dynamic>()) : null,
      llmChoice: j['llm_choice'] is Map ? LlmChoice.fromJson((j['llm_choice'] as Map).cast<String, dynamic>()) : null,
      fixesWaiting: (j['fixes_waiting'] as num?)?.toInt() ?? 0,
      redubFixes: (j['redub_fixes'] as num?)?.toInt(),
      fixesQueued: j['fixes_queued'] as bool? ?? false,
      redubStopped: j['redub_stopped'] is Map ? RedubStopped.fromJson((j['redub_stopped'] as Map).cast<String, dynamic>()) : null,
      diskNeedGb: (j['disk_need_gb'] as num?)?.toInt(),
    );
  }

  /// The video's file name as it is on disk (shown on hover).
  String get fileName => file.split(RegExp(r'[/\\]')).last;

  /// "Grand Blue · S01E01 · 3:01–4:24": the file name cleaned of release tags, plus the clip.
  String get title {
    var stem = fileName;
    final dot = stem.lastIndexOf('.');
    if (dot > 0) stem = stem.substring(0, dot);
    var base = cleanTitle(stem);
    if (base.isEmpty) base = id;
    if (full || start == null) return base;
    final s0 = parseClock(start!);
    if (s0 == null) return '$base · from $start';
    return duration == null ? '$base · from ${clock(s0)}' : '$base · ${clock(s0)}–${clock(s0 + duration!)}';
  }

  /// Seconds left now: the engine's estimate minus the time since it was read.
  double? get etaNow {
    if (etaS == null) return null;
    final gone = fetchedAt == null ? 0 : DateTime.now().difference(fetchedAt!).inMilliseconds / 1000;
    return (etaS! - gone).clamp(0, double.infinity).toDouble();
  }

  bool get isFinished => state == JobState.done || state == JobState.partial || state == JobState.failed;

  /// Stopped by the user (Cancel): shown as "Cancelled", not as a failure.
  bool get isCancelled => state == JobState.failed && error?.code == 'cancelled';
}

/// One object from `WS /v1/events` (or `GET /v1/jobs/{id}/events`).
class EngineEvent {
  const EngineEvent({
    required this.type,
    required this.job,
    required this.ts,
    this.state,
    this.stage,
    this.chunk,
    this.chunks,
    this.etaS,
    this.message,
    this.error,
    this.output,
    this.partial,
    this.code,
    this.reason,
  });

  /// `resumed`: why the job goes on (quota reset, "internet", "disk", "battery", "restart", "fixes").
  final String? reason;

  final String type;
  final String? job;
  final double ts;
  final String? state;
  final String? stage;
  final int? chunk;
  final int? chunks;
  final double? etaS;
  final String? message;
  final ApiError? error;
  final String? output;
  final bool? partial;
  final String? code;

  factory EngineEvent.fromJson(Map<String, dynamic> j) {
    final err = j['error'];
    return EngineEvent(
      type: j['type'] as String? ?? 'unknown',
      job: j['job'] as String?,
      ts: (j['ts'] as num?)?.toDouble() ?? 0,
      state: j['state'] as String?,
      stage: j['stage'] as String?,
      chunk: (j['chunk'] as num?)?.toInt(),
      chunks: (j['chunks'] as num?)?.toInt(),
      etaS: (j['eta_s'] as num?)?.toDouble(),
      message: j['message'] as String?,
      error: err is Map ? ApiError.fromJson(err.cast<String, dynamic>()) : null,
      output: j['output'] as String?,
      partial: j['partial'] as bool?,
      code: j['code'] as String?,
      reason: j['reason'] as String?,
    );
  }
}

/// Options for `POST /v1/jobs` (all optional).
class JobOptions {
  const JobOptions(
      {this.gpu,
      this.start,
      this.duration,
      this.quality,
      this.gpuFallback = const [],
      this.series,
      this.subtitlesOnly = false,
      this.kaggleParallel = true,
      this.audioTrack,
      this.sourceLanguage,
      this.dubAnyway = false});

  /// M8b, per video (the add-video card): the audio track to dub from, the spoken language the user chose,
  /// and "Dub anyway" for a video Kodama took for English.
  final int? audioTrack;
  final String? sourceLanguage;
  final bool dubAnyway;

  JobOptions forVideo({int? audioTrack, String? sourceLanguage, bool dubAnyway = false}) => JobOptions(
      gpu: gpu, start: start, duration: duration, quality: quality, gpuFallback: gpuFallback, series: series,
      subtitlesOnly: subtitlesOnly, kaggleParallel: kaggleParallel, audioTrack: audioTrack,
      sourceLanguage: sourceLanguage, dubAnyway: dubAnyway);

  /// Settings → "Use Kaggle in parallel when the queue is long" (`kaggle_parallel`, engine default on).
  final bool kaggleParallel;

  /// M6b: only make an English subtitle track (`mode: subtitles`): no dub, no GPU.
  final bool subtitlesOnly;

  /// `manual | colab | kaggle`.
  final String? gpu;

  /// A clip: `start` ("13:30") + `duration` (seconds). Without them: the whole video.
  final String? start;
  final double? duration;

  /// `fast | high`.
  final String? quality;

  /// Other GPU providers to try, in order, when [gpu] cannot run the job at all.
  final List<String> gpuFallback;

  /// The series the user confirmed or typed (M6); null: recognised from the file name.
  final String? series;

  JobOptions withSeries(String? s) => JobOptions(
      gpu: gpu, start: start, duration: duration, quality: quality, gpuFallback: gpuFallback, series: s,
      subtitlesOnly: subtitlesOnly, kaggleParallel: kaggleParallel, audioTrack: audioTrack,
      sourceLanguage: sourceLanguage, dubAnyway: dubAnyway);

  Map<String, dynamic> toJson() => {
        'audio_track': ?audioTrack,
        'source_language': ?sourceLanguage,
        if (dubAnyway) 'dub_anyway': true,
        if (series != null && series!.isNotEmpty) 'series': series,
        if (subtitlesOnly) 'mode': 'subtitles',
        if (!kaggleParallel) 'kaggle_parallel': false,
        if (gpu != null) 'gpu': gpu,
        if (quality != null) 'quality': quality,
        if (gpuFallback.isNotEmpty) 'gpu_fallback': gpuFallback,
        if (start != null && start!.isNotEmpty) 'start': start,
        if (duration != null) 'duration': duration,
      };
}

/// Where each key comes from in the engine: `app`, `env` or null (missing). Never the values.
typedef KeySources = Map<String, String?>;

/// "13:30" / "1:02:03" / "75" -> seconds.
double? parseClock(String t) {
  double secs = 0;
  if (t.trim().isEmpty) return null;
  for (final p in t.trim().split(':')) {
    final v = double.tryParse(p.trim());
    if (v == null || v < 0) return null;
    secs = secs * 60 + v;
  }
  return secs;
}

/// The clip length from "Only a clip": the second field is an end time when it has a colon ("3:45"), otherwise
/// seconds ("120"). Null when it does not make a clip (no start, end before start, …).
double? clipLength(String start, String endOrSeconds) {
  final a = parseClock(start);
  final b = endOrSeconds.trim();
  if (a == null || b.isEmpty) return null;
  final len = b.contains(':') ? (parseClock(b) ?? -1) - a : double.tryParse(b.replaceAll(RegExp(r'\s*s$'), '')) ?? -1;
  return len > 0 ? len : null;
}

/// Seconds -> "13:30" or "1:02:03".
String clock(double s) {
  final t = s.round();
  final h = t ~/ 3600, m = (t % 3600) ~/ 60, sec = t % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(sec)}' : '$m:${two(sec)}';
}

/// Plain words for a GPU provider id.
String providerName(String? id) => switch (id) {
      'colab' => 'Colab',
      'kaggle' => 'Kaggle',
      'manual' => 'Manual',
      'local' || 'local_nvidia' => PlatformWords.thisComputer,
      _ => id ?? 'GPU',
    };

/// `GET /v1/system`.
class SystemInfo {
  const SystemInfo({
    required this.os,
    required this.chip,
    this.ramGb,
    this.diskFreeGb,
    required this.gpuKind,
    this.gpuName,
    this.ffmpeg,
    this.gpuProviders = const [],
    this.llm = const [],
    this.localGpu,
  });

  /// M7d: can this computer make the voices itself (null: an older engine).
  final LocalGpu? localGpu;

  final String os;
  final String chip;
  final int? ramGb;
  final int? diskFreeGb;
  final String gpuKind; // nvidia | apple | none
  final String? gpuName;
  final String? ffmpeg;
  final List<ProviderStatus> gpuProviders;
  final List<Map<String, dynamic>> llm;

  factory SystemInfo.fromJson(Map<String, dynamic> j) {
    final gpu = (j['gpu'] as Map?)?.cast<String, dynamic>() ?? const {};
    final comp = (j['components'] as Map?)?.cast<String, dynamic>() ?? const {};
    final prov = (j['providers'] as Map?)?.cast<String, dynamic>() ?? const {};
    return SystemInfo(
      os: j['os'] as String? ?? '',
      chip: j['chip'] as String? ?? '',
      ramGb: (j['ram_gb'] as num?)?.toInt(),
      diskFreeGb: (j['disk_free_gb'] as num?)?.toInt(),
      gpuKind: gpu['kind'] as String? ?? 'none',
      gpuName: gpu['name'] as String?,
      ffmpeg: comp['ffmpeg'] as String?,
      gpuProviders: [
        for (final p in (prov['gpu'] as List? ?? const [])) ProviderStatus.fromJson((p as Map).cast<String, dynamic>()),
      ],
      llm: [for (final p in (prov['llm'] as List? ?? const [])) (p as Map).cast<String, dynamic>()],
      localGpu: j['local_gpu'] is Map ? LocalGpu.fromJson((j['local_gpu'] as Map).cast<String, dynamic>()) : null,
    );
  }
}

class ProviderStatus {
  const ProviderStatus({required this.id, required this.status, this.message, this.quota, this.note, this.usage});

  final String id;
  final String status; // ready | unavailable | not_implemented
  final String? message;
  final String? quota;

  /// v1.0.3: what Kodama itself used this period (Colab units, Kaggle hours), shown once the account is connected.
  final GpuUsage? usage;

  /// A plain note where no quota can be tracked (manual).
  final String? note;

  factory ProviderStatus.fromJson(Map<String, dynamic> j) => ProviderStatus(
        id: j['id'] as String,
        status: j['status'] as String? ?? 'unavailable',
        message: j['message'] as String?,
        quota: j['quota'] as String?,
        note: j['note'] as String?,
        usage: j['usage'] is Map ? GpuUsage.fromJson(Map<String, dynamic>.from(j['usage'] as Map)) : null,
      );
}

/// `usage` of a GPU provider (docs/API.md `GET /v1/system`): Kodama's own use this period; `limit` null = no fixed
/// total (Colab Free).
class GpuUsage {
  const GpuUsage({required this.used, required this.unit, required this.per, this.limit});

  final double used;
  final String unit; // "compute units" | "hours"
  final String per; // "month" | "week"
  final double? limit;

  factory GpuUsage.fromJson(Map<String, dynamic> j) => GpuUsage(
        used: (j['used'] as num?)?.toDouble() ?? 0,
        unit: j['unit'] as String? ?? '',
        per: j['per'] as String? ?? '',
        limit: (j['limit'] as num?)?.toDouble(),
      );

  static String _n(double v) => v >= 10 || v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

  /// "Kodama used ~1.4 units this month" · "… ~1.4 of 100 units this month" · "… ~3 of 30 hours this week".
  String get text {
    final u = unit == 'compute units' ? 'units' : unit;
    final of = limit == null ? '' : ' of ${_n(limit!)}';
    return 'Kodama used ~${_n(used)}$of $u this $per';
  }
}

/// `POST /v1/providers/{id}/test`.
class ProviderTest {
  const ProviderTest({required this.id, required this.ok, required this.message, this.action, this.code, this.source});

  final String id;
  final bool ok;
  final String message;
  final String? action;
  final String? code;
  final String? source;

  factory ProviderTest.fromJson(Map<String, dynamic> j) => ProviderTest(
        id: j['id'] as String? ?? '',
        ok: j['ok'] as bool? ?? false,
        message: j['message'] as String? ?? '',
        action: j['action'] as String?,
        code: j['code'] as String?,
        source: j['source'] as String?,
      );
}

/// `POST /v1/providers/colab/signin`.
class SignInState {
  const SignInState(this.state, {this.url, this.message, this.action, this.account});

  final String state; // signed_in | signed_out | needs_code | failed
  final String? url;
  final String? account; // signed_in: the Google account, when known
  final String? message;
  final String? action;

  factory SignInState.fromJson(Map<String, dynamic> j) => SignInState(j['state'] as String? ?? 'failed',
      url: j['url'] as String?, message: j['message'] as String?, action: j['action'] as String?, account: j['account'] as String?);
}

/// `GET /v1/storage`.
class StorageItem {
  const StorageItem({required this.id, required this.label, required this.note, required this.bytes, required this.canClean});

  final String id;
  final String label;
  final String note;
  final int bytes;
  final bool canClean;

  factory StorageItem.fromJson(Map<String, dynamic> j) => StorageItem(
        id: j['id'] as String,
        label: j['label'] as String? ?? '',
        note: j['note'] as String? ?? '',
        bytes: (j['bytes'] as num?)?.toInt() ?? 0,
        canClean: j['can_clean'] as bool? ?? false,
      );
}

String bytesText(int b) {
  if (b < 1000) return '$b B';
  if (b < 1e6) return '${(b / 1e3).toStringAsFixed(0)} KB';
  if (b < 1e9) return '${(b / 1e6).toStringAsFixed(0)} MB';
  return '${(b / 1e9).toStringAsFixed(1)} GB';
}

/// M8c `activity`: uploading / downloading, which part of how many.
/// M8b `manual` (docs/API.md "Manual GPU"): the job zip the user gives the notebook.
class ManualRun {
  const ManualRun({required this.jobZip, this.exists = true, this.inDrive = false});

  factory ManualRun.fromJson(Map<String, dynamic> j) => ManualRun(
        jobZip: j['job_zip'] as String? ?? '',
        exists: j['exists'] as bool? ?? false,
        inDrive: j['in_drive'] as bool? ?? false,
      );

  final String jobZip;
  final bool exists;

  /// Also copied to the Google Drive folder the notebook reads (Google Drive for desktop).
  final bool inDrive;
}

/// `POST /v1/notebook`: a fresh copy of this app version's notebook.
class NotebookCopy {
  const NotebookCopy({required this.path, required this.version, required this.colabUrl});

  factory NotebookCopy.fromJson(Map<String, dynamic> j) => NotebookCopy(
        path: j['notebook'] as String? ?? '',
        version: j['version'] as String? ?? '',
        colabUrl: j['colab_url'] as String? ?? 'https://colab.research.google.com/',
      );

  final String path;
  final String version;
  final String colabUrl;
}

class JobActivity {
  const JobActivity(this.kind, {this.part, this.of});

  final String kind;
  final int? part;
  final int? of;

  factory JobActivity.fromJson(Map<String, dynamic> j) => JobActivity(j['kind'] as String? ?? 'uploading',
      part: (j['part'] as num?)?.toInt(), of: (j['of'] as num?)?.toInt());

  /// "Uploading part 2 of 9" / "Downloading the results".
  String get text {
    if (kind == 'reusing') return 'Reusing saved work…'; // Try again skips what is already done
    final verb = kind == 'downloading' ? 'Downloading' : 'Uploading';
    if (part != null && of != null) return '$verb part $part of $of';
    return kind == 'downloading' ? 'Downloading the results' : 'Uploading the video';
  }
}

/// M8c `GET|PUT /v1/lifecycle` settings.
class LifecycleSettings {
  const LifecycleSettings({this.resumeOnStart = true, this.batteryPause = false});

  final bool resumeOnStart;
  final bool batteryPause;

  factory LifecycleSettings.fromJson(Map<String, dynamic> j) {
    final s = (j['settings'] as Map?)?.cast<String, dynamic>() ?? const {};
    return LifecycleSettings(
        resumeOnStart: s['resume_on_start'] as bool? ?? true, batteryPause: s['battery_pause'] as bool? ?? false);
  }
}

class JobNotice {
  const JobNotice(this.message, [this.details]);

  final String message;
  final String? details;

  factory JobNotice.fromJson(Map<String, dynamic> j) => JobNotice(j['message'] as String? ?? '', j['details'] as String?);
}

/// `source` of a job: `subtitles` | `translated` | `transcribed`, the spoken language, a note.
class JobSource {
  const JobSource(this.mode, {this.language, this.note});

  final String mode;
  final String? language;
  final String? note;

  factory JobSource.fromJson(Map<String, dynamic> j) =>
      JobSource(j['mode'] as String? ?? 'subtitles', language: j['language'] as String?, note: j['note'] as String?);
}


/// `job.queue`: a place in the line for the shared Colab session.
class JobQueue {
  const JobQueue({required this.place, required this.label, this.waitS, this.readyS, this.setupS});

  /// 1 = runs next; 0 = this job is setting up the session.
  final int place;

  /// Until its dub is ready (the wait + its own GPU and finishing time); null: unknown.
  final double? readyS;

  /// place 0: how long the GPU setup takes.
  final double? setupS;

  static String _mins(double s) {
    final m = (s / 60).round().clamp(1, 1 << 30);
    return m < 60 ? '$m min' : '${m ~/ 60} h ${(m % 60).toString().padLeft(2, '0')} min';
  }

  /// Where the job stands, for the card: "On Colab: setting up the GPU (about 5 min)" or
  /// "Starts in ~11 min · ready in ~16 min".
  String get whereText {
    if (place == 0) return 'On Colab: setting up the GPU${setupS == null ? '' : ' (about ${_mins(setupS!)})'}';
    final w = waitS, r = readyS;
    if (w == null) return '$label on Colab';
    return 'Starts in ~${_mins(w)}${r == null ? '' : ' · ready in ~${_mins(r)}'}';
  }

  /// "Next on Colab", "2nd in queue", …
  final String label;

  /// Expected wait in seconds (null: unknown).
  final double? waitS;

  /// The label, plus the expected wait when it is known ("2nd in queue, about 25 min").
  String get text {
    if (place == 0) return 'Setting up the GPU';
    final w = waitS;
    if (w == null || w < 60) return label;
    final m = (w / 60).round();
    return '$label, about ${m < 60 ? '$m min' : '${m ~/ 60} h ${(m % 60).toString().padLeft(2, '0')} min'}';
  }

  factory JobQueue.fromJson(Map<String, dynamic> j) => JobQueue(
        place: (j['place'] as num?)?.toInt() ?? 1,
        label: j['label'] as String? ?? 'Waiting',
        waitS: (j['wait_s'] as num?)?.toDouble(),
        readyS: (j['ready_s'] as num?)?.toDouble(),
        setupS: (j['setup_s'] as num?)?.toDouble(),
      );
}


/// `GET /v1/gpu/settings` (M6c): optional ways to skip the Colab setup wait (both off by default).
class GpuSettings {
  const GpuSettings({
    this.keepAfterMin = 0,
    this.warmupOnFix = false,
    this.idleUnitsPer10Min,
    this.envCache = const {},
    this.colabPlan,
  });

  /// v1.0.3: the user's Colab plan, `free` | `pro` (100 units a month) | `pro_plus` (500); null = not chosen yet.
  final String? colabPlan;

  /// M7c "Speed up GPU setup": per provider (`colab`, `kaggle`).
  final Map<String, EnvCache> envCache;

  /// 0 or 10: keep a finished job's Colab session set up this long for the next job / re-dub.
  final int keepAfterMin;

  /// Start setting a Colab GPU up when the first fix of a review is added.
  final bool warmupOnFix;

  /// What 10 idle minutes cost on Colab.
  final double? idleUnitsPer10Min;

  factory GpuSettings.fromJson(Map<String, dynamic> j) => GpuSettings(
        keepAfterMin: (j['keep_after_min'] as num?)?.toInt() ?? 0,
        warmupOnFix: j['warmup_on_fix'] == true,
        idleUnitsPer10Min: (j['idle_units_per_10min'] as num?)?.toDouble(),
        colabPlan: j['colab_plan'] as String?,
        envCache: {
          for (final e in ((j['env_cache'] as Map?) ?? const {}).entries)
            if (e.value is Map) '${e.key}': EnvCache.fromJson(Map<String, dynamic>.from(e.value as Map)),
        },
      );
}

/// One provider's stored GPU setup (M7c, docs/API.md "Speed up GPU setup").
class EnvCache {
  const EnvCache({this.available = true, this.status = 'off', this.bytes, this.savedAt, this.message});

  /// false: this provider cannot keep a copy yet (Colab until Kodama's own Google sign-in); `message` says why.
  final bool available;

  /// off | on | deleting | unavailable
  final String status;
  final int? bytes;
  final String? savedAt;
  final String? message;

  bool get on => status == 'on';

  factory EnvCache.fromJson(Map<String, dynamic> j) => EnvCache(
        available: j['available'] != false,
        status: j['status'] as String? ?? 'off',
        bytes: (j['bytes'] as num?)?.toInt(),
        savedAt: j['saved_at'] as String?,
        message: j['message'] as String?,
      );
}


final _tagWords = RegExp(
    r'\b(?:\d{3,4}p|4K|UHD|BD|BDRip|Blu-?Ray|WEB(?:-?DL|-?Rip)?|HDTV|DVD(?:Rip)?|AV1|HEVC|AVC|x26[45]|H ?26[45]|'
    r'AAC(?: ?2 ?0)?|FLAC|Opus|AC3|E-?AC-?3|DTS|10 ?bit|8 ?bit|Hi10P?|Dual[ -]Audio|Multi[ -]?Subs?|REPACK|Uncensored|'
    r'PROPER|iNTERNAL|WEBRip|HDR(?:10)?|DDP?(?: ?\d(?: \d)?)?|[MEH]Subs?|Subbed|AMZN|DSNP|HIDIVE|ToonsHub|Erai-raws|'
    r'SubsPlease|Judas|EMBER|ASW|Yameii|VARYG)\b',
    caseSensitive: false);

/// Short release words that are only tags in capitals ("CR", "KOR"), so "Cr" or "Nf" inside a title stay.
final _capsTags = RegExp(r'\b(?:CR|NF|ADN|KOR|JPN|JAP|ENG|CHI|SPA|FRE|GER|ITA|POR|RUS|ARA)\b');

/// A video's name in words: "[Trix] Grand Blue S01E01 (BD 1080p AV1) [BE5A9AD6]" → "Grand Blue · S01E01".
/// Release groups and hashes in brackets, codecs, resolutions and sources are dropped; an episode number
/// (S01E01, or "Name - 05") is set apart. Never empty unless the name was.
String cleanTitle(String stem) {
  var s = stem.replaceAll(RegExp(r'\[[^\]]*\]'), ' '); // [Trix], [BE5A9AD6], [Multi Subs]
  s = s.replaceAllMapped(RegExp(r'\(([^)]*)\)'), (m) => _tagWords.hasMatch(m[1]!) ? ' ' : m[0]!); // (BD 1080p AV1)
  s = s.replaceAll(RegExp(r'[_.]+'), ' ');
  final tagged = _tagWords.hasMatch(s) || _capsTags.hasMatch(s);
  s = s.replaceAll(_tagWords, ' ').replaceAll(_capsTags, ' ');
  s = s.replaceAll(RegExp(r'\b[0-9A-F]{8}\b'), ' '); // a CRC without brackets
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  // a release group glued on with a dash at the end ("x264-GRP", "MSubs-ToonsHub"), only in a name with release tags
  if (tagged) s = s.replaceAll(RegExp(r'(?:^|\s|(?<=\S))-[A-Za-z0-9]+$'), '').trim();
  s = s.replaceAll(RegExp(r'^[-–·\s]+|[-–·\s]+$'), '');
  final ep = RegExp(r'^(.*?)\s*-?\s*\b(S\d{1,2}\s?E\d{1,4})\b\s*-?\s*(.*)$', caseSensitive: false).firstMatch(s);
  if (ep != null && ep[1]!.isNotEmpty) {
    final code = ep[2]!.toUpperCase().replaceAll(' ', '');
    final name = ep[1]!;
    // the series name repeated after the episode code ("Tomb Raider King S01E12 Tomb Raider King")
    var rest = ep[3]!.replaceAll(RegExp(RegExp.escape(name), caseSensitive: false), ' ');
    rest = rest.replaceAll(RegExp(r'\s+'), ' ').replaceAll(RegExp(r'^[-–·\s]+|[-–·\s]+$'), '');
    return [name, code, if (rest.isNotEmpty) rest].join(' · ');
  }
  final dash = RegExp(r'^(.+?)\s+-\s+(\d{1,4})(?:\s*-?\s*(.*))?$').firstMatch(s);
  if (dash != null) {
    return [dash[1]!, 'Episode ${int.parse(dash[2]!)}', if ((dash[3] ?? '').isNotEmpty) dash[3]!].join(' · ');
  }
  if (s.isEmpty) return stem.replaceAll(RegExp(r'[_.]+'), ' ').trim();
  return s;
}

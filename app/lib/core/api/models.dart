/// Data shapes of the engine API (docs/API.md v1). Plain immutable classes parsed by hand:
/// the app reads only the fields documented there and ignores the rest.
library;

/// `{"error": {"code", "message", "action"}}`: every engine error, in a response or an event.
class ApiError implements Exception {
  const ApiError(this.code, this.message, this.action);

  final String code;
  final String message;
  final String action;

  factory ApiError.fromJson(Map<String, dynamic> j) => ApiError(
        j['code'] as String? ?? 'unknown',
        j['message'] as String? ?? 'Unknown error.',
        j['action'] as String? ?? '',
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
  });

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

  factory Job.fromJson(Map<String, dynamic> j) {
    final progress = (j['progress'] as Map?)?.cast<String, dynamic>() ?? const {};
    final remote = (progress['remote'] as Map?)?.cast<String, dynamic>() ?? const {};
    final err = j['error'];
    return Job(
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
    );
  }

  String get name {
    final base = file.split('/').last;
    return clipId != null && clipId!.isNotEmpty && clipId != base.split('.').first ? '$base  ·  $clipId' : base;
  }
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
  });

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
    );
  }
}

/// Options for `POST /v1/jobs` (all optional).
class JobOptions {
  const JobOptions({this.gpu, this.start, this.duration});

  /// `manual | colab | kaggle`.
  final String? gpu;

  /// A clip: `start` ("13:30") + `duration` (seconds). Without them: the whole video.
  final String? start;
  final double? duration;

  Map<String, dynamic> toJson() => {
        if (gpu != null) 'gpu': gpu,
        if (start != null && start!.isNotEmpty) 'start': start,
        if (duration != null) 'duration': duration,
      };
}

/// Where each key comes from in the engine: `app`, `env` or null (missing). Never the values.
typedef KeySources = Map<String, String?>;

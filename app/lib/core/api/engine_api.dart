import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'models.dart';

/// Where a running engine listens (from `engine.json` or its first stdout line).
class EngineConnection {
  const EngineConnection({required this.port, required this.token, this.pid});

  final int port;
  final String token;
  final int? pid;

  String get baseUrl => 'http://127.0.0.1:$port/v1';
  Uri get eventsUri => Uri.parse('ws://127.0.0.1:$port/v1/events');

  factory EngineConnection.fromJson(Map<String, dynamic> j) => EngineConnection(
        port: (j['port'] as num).toInt(),
        token: j['token'] as String,
        pid: (j['pid'] as num?)?.toInt(),
      );

  @override
  bool operator ==(Object other) => other is EngineConnection && other.port == port && other.token == token;

  @override
  int get hashCode => Object.hash(port, token);
}

/// The HTTP part of docs/API.md that the app uses. The only way the app talks to the engine
/// (with [EngineEvents] for the WebSocket). Tests replace it with a fake.
abstract class EngineApi {
  Future<List<Job>> listJobs();
  Future<Job> getJob(String id);
  Future<List<Job>> createJobs(List<String> files, {String? outputDir, JobOptions options, bool start});

  /// `start | pause | resume | cancel`.
  Future<Job> action(String id, String action, {String? gpu});
  Future<KeySources> putKeys(Map<String, String?> keys);
  Future<KeySources> getKeys();
  Future<void> shutdown();

  /// M8c: tray "Pause all" / "Pause and quit": every working job pauses; nothing continues by itself.
  Future<List<String>> pauseAll();

  /// M8c: "Resume automatically on start", "Pause when the battery is low".
  Future<LifecycleSettings> lifecycle();
  Future<LifecycleSettings> setLifecycle({bool? resumeOnStart, bool? batteryPause});

  Future<void> deleteJob(String id);

  /// A JPEG frame of the job's video, or null.
  Future<Uint8List?> thumbnail(String id);

  /// The job's step log (the last 200 kB), for "Show log".
  Future<String> jobLog(String id);

  /// M7d fixes: "Locate file…" — the finished job's video is now at [file].
  Future<Job> locateOutput(String id, String file);

  /// M8b manual GPU: a fresh copy of this app version's notebook (`POST /v1/notebook`).
  Future<NotebookCopy> notebook();

  /// M8b manual GPU: the results zip the notebook saved (`POST /v1/jobs/{id}/results`).
  Future<Job> importResults(String id, String file);

  Future<SystemInfo> system();
  Future<ProviderTest> testProvider(String id);

  /// No [code]: start (or check) the Colab sign-in. With [code]: finish it.
  Future<SignInState> colabSignIn({String? code});

  /// Who is signed in to Colab on this Mac (signed_in + account | signed_out | needs_code).
  Future<SignInState> colabSignInState();

  /// Remove this Mac's Colab login.
  Future<void> colabSignOut();
  Future<List<StorageItem>> storage();
  Future<int> cleanup(List<String> items);

  // ---- M6c GPU settings (docs/API.md "GPU settings")
  Future<GpuSettings> gpuSettings();
  Future<GpuSettings> setGpuSettings({int? keepAfterMin, bool? warmupOnFix, String? colabPlan});

  /// M7c: turn "Speed up GPU setup" on or off for a provider (Kaggle for now).
  Future<GpuSettings> setEnvCache(String provider, bool on);

  /// M7c: turn it off and delete the stored copy.
  Future<GpuSettings> deleteEnvCache(String provider);

  /// Start setting a Colab GPU up for the next job / re-dub; answers "warming" | "ready" | "busy" | "unavailable".
  Future<String> warmup();

  // ---- M5 player + review
  /// `null` while the job has no video yet (`404 no_output`).
  Future<MediaInfo?> media(String id);
  Future<LinesInfo> lines(String id);

  /// Only the changed fields per line: `{"id": 22, "dub_text": …, "character": …, "skip": true}`.
  Future<LinesInfo> patchLines(String id, List<Map<String, Object?>> changes);
  Future<List<NameInfo>> names(String id);

  /// `say: null` gives the name back to the automatic checks.
  Future<List<NameInfo>> setNames(String id, Map<String, String?> say);
  Future<RedubEstimate> redubEstimate(String id, List<int> lineIds);
  /// [after]: "Apply when this finishes" — the saved fixes start by themselves after the running re-dub.
  Future<Job> redub(String id, List<int> lineIds, {bool after = false});

  // ---- M5b quick fixes
  /// Who the line's original voice sounds like, best first (at most 3).
  Future<List<VoiceMatch>> lineVoices(String id, int line);

  /// A new English line, not saved. [mode]: `subtitle` (re-adapt) or `shorter` (fits the Japanese timing).
  Future<AdaptedLine> adaptLine(String id, int line, String mode);

  /// The user's words → proposed fixes, never saved.
  Future<Described> describe(String id, String text, {double? atS});

  /// M7e part 2 "Ask Kodama": a proposal of concrete changes (video seconds); nothing saved or run.
  Future<AskAnswer> ask(String id, String text, {List<double>? range, double? atS, bool allowLower = false});
  Future<List<LineVersion>> lineVersions(String id, int line);

  /// The voice of an earlier version (WAV bytes).
  Future<Uint8List> versionAudio(String id, int line, int version);

  /// That version's settings become the line's pending fix → the lines.
  Future<LinesInfo> revertLine(String id, int line, int version);

  /// Dub quality: the clarity check on a job's script + proposed rewrites (no GPU, nothing saved).
  Future<ClarityCheck> clarity(String id, {List<int>? lineIds});

  /// Watch & review work saved in the engine (fixes waiting, marks, drafts, the dismissed clarity offer).
  Future<ReviewWork> reviewWork(String id);

  /// Save the keys in [work] (`fixes`, `names`, `marks`, `drafts`, `clarity_dismissed`); the rest stay.
  Future<ReviewWork> saveReviewWork(String id, Map<String, Object?> work);

  // M6: series and the voice library
  Future<List<SeriesInfo>> listSeries();
  Future<SeriesGuess> guessSeries(String file);

  /// M6b: the video's tracks and how its English is made (no GPU).
  /// M8b: [audioTrack] / [language] / [force] are the user's choices on the add-video card (planned again).
  Future<SourceInfo> sourceInfo(String file, {int? audioTrack, String? language, bool force = false});

  /// `POST /v1/estimate`: the pre-flight estimate of videos in the add-videos list (nothing is created).
  Future<BatchEstimate> estimateVideos(List<EstimateRequest> videos, {String? gpu});

  /// `GET` / `PUT /v1/drafts`: the add-videos list, kept in the job database.
  Future<List<VideoDraft>> drafts();
  Future<List<VideoDraft>> putDrafts(List<VideoDraft> drafts);

  /// M8b: prepare a finished job again (its dub cache was cleared), so Watch & review and Fix work.
  Future<Job> prepareAgain(String id);
  Future<SeriesInfo> setSeriesKeep(String id, bool keep);

  /// Deletes the voice library only (the name pronunciations stay) → bytes freed.
  Future<int> deleteSeries(String id);
  Future<SeriesVoices> seriesVoices(String id);

  /// One change: `{"rename": {...}}`, `{"merge": {...}}` or `{"reference": {...}}`.
  Future<SeriesVoices> patchVoices(String id, Map<String, Object?> change);
  Future<Uint8List> voiceSample(String id, String character, {List<String>? clips});

  /// M7e "I don't like this voice": 2–3 other voices of [character] from the series library.
  Future<VoiceAlternatives> voiceAlternatives(String id, String character);
  Future<Uint8List> clipAudio(String id, String clip);
  Future<List<SeriesName>> seriesNames(String id);
  Future<List<SeriesName>> setSeriesNames(String id, Map<String, String?> say);

  /// M7d: the language-model providers (`GET /v1/llm`).
  Future<LlmInfo> llm();

  /// `PUT /v1/llm`: any of order, models, custom.
  Future<LlmInfo> setLlm({
    List<String>? order,
    Map<String, String?>? models,
    String? customUrl,
    String? customModel,
    String? fallback,
    int? askTimeoutMin,
  });

  /// M7e: answer "the best model isn't available" (`continue` · `wait` · `provider` + [provider]).
  Future<Job> llmChoice(String id, String choice, {String? provider});

  /// M7e: the lines a lower-grade model wrote and the re-dub estimate (`GET …/improve`); `POST` starts it.
  Future<ImproveOffer> improveOffer(String id);
  Future<Job> improve(String id);

  /// v1.0.5: lines of an older dub whose voice was chosen by a name (`GET …/revoice`); `POST` re-voices them.
  Future<RevoiceOffer> revoiceOffer(String id);
  Future<Job> revoice(String id);

  /// M7e: a series' translation style; [name] for a series named on the add-video card but not saved yet.
  Future<StyleInfo> seriesStyle(String seriesId, {String? name});

  /// `PUT …/style`: saves it and lists what a re-dub would change. Never re-dubs.
  Future<StyleInfo> setSeriesStyle(String seriesId, TranslationStyle style, {String? name});

  /// `POST …/style/redub`: re-dub those lines (after the user agreed).
  Future<List<Job>> styleRedub(String seriesId, List<StyleRedub> jobs);

  /// M7e "What happened?" for a failed job.
  Future<Explained> explain(String id);

  /// Ollama / LM Studio running on this computer (`GET /v1/llm/local`).
  Future<List<LocalServer>> localLlms();

  /// `GET /v1/health`: the engine's self-check.
  Future<HealthInfo> health();

  /// `POST /v1/repair`: what the engine can fix itself (e.g. a model).
  Future<HealthInfo> repair(List<String> items);

  /// M7d: this computer as a GPU (`GET /v1/gpu/local`), its download (after the user agreed), removing it.
  Future<LocalGpu> localGpu();
  Future<LocalGpu> installLocalGpu();
  Future<LocalGpu> removeLocalGpu();

  /// `GET /v1/jobs/{id}/preflight` (M7d: with the language models' limits and when the rest continues).
  Future<Preflight> preflight(String id);
}

class HttpEngineApi implements EngineApi {
  HttpEngineApi(this.connection, {Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              baseUrl: connection.baseUrl,
              connectTimeout: const Duration(seconds: 5),
              receiveTimeout: const Duration(seconds: 120), // creating a job runs ffprobe
              headers: {'Authorization': 'Bearer ${connection.token}'},
              contentType: Headers.jsonContentType,
            ));

  final EngineConnection connection;
  final Dio _dio;

  Future<T> _call<T>(Future<Response<dynamic>> Function() send, T Function(dynamic data) parse) async {
    try {
      final r = await send();
      return parse(r.data);
    } on DioException catch (e) {
      final data = e.response?.data;
      if (data is Map && data['error'] is Map) {
        throw ApiError.fromJson((data['error'] as Map).cast<String, dynamic>());
      }
      throw const ApiError('engine_unreachable', 'The engine did not answer.',
          'Wait a moment: the app restarts the engine by itself. If it keeps failing, see Settings → Engine.');
    }
  }

  static Map<String, dynamic> _map(dynamic d) => (d as Map).cast<String, dynamic>();
  static List<Job> _jobs(dynamic d) =>
      ((_map(d)['jobs'] as List?) ?? const []).map((e) => Job.fromJson(_map(e))).toList();
  static KeySources _keys(dynamic d) => (_map(d)['keys'] as Map).cast<String, String?>();

  @override
  Future<List<Job>> listJobs() => _call(() => _dio.get('/jobs'), _jobs);

  @override
  Future<Job> getJob(String id) => _call(() => _dio.get('/jobs/$id'), (d) => Job.fromJson(_map(d)));

  @override
  Future<List<Job>> createJobs(List<String> files,
          {String? outputDir, JobOptions options = const JobOptions(), bool start = false}) =>
      _call(
          () => _dio.post('/jobs', data: {
                'files': files,
                'output_dir': ?outputDir,
                'options': options.toJson(),
                if (start) 'start': true,
              }),
          _jobs);

  @override
  Future<Job> action(String id, String action, {String? gpu}) =>
      _call(() => _dio.post('/jobs/$id/$action', data: {'gpu': ?gpu}), (d) => Job.fromJson(_map(d)));

  @override
  Future<KeySources> putKeys(Map<String, String?> keys) => _call(() => _dio.put('/keys', data: keys), _keys);

  @override
  Future<KeySources> getKeys() => _call(() => _dio.get('/keys'), _keys);

  @override
  Future<void> shutdown() => _call(() => _dio.post('/shutdown'), (_) {});

  @override
  Future<List<String>> pauseAll() => _call(() => _dio.post('/jobs/pause-all'),
      (d) => ((_map(d)['paused'] as List?) ?? const []).cast<String>());

  @override
  Future<LifecycleSettings> lifecycle() =>
      _call(() => _dio.get('/lifecycle'), (d) => LifecycleSettings.fromJson(_map(d)));

  @override
  Future<LifecycleSettings> setLifecycle({bool? resumeOnStart, bool? batteryPause}) => _call(
      () => _dio.put('/lifecycle', data: {
            'resume_on_start': ?resumeOnStart,
            'battery_pause': ?batteryPause,
          }),
      (d) => LifecycleSettings.fromJson(_map(d)));

  @override
  Future<void> deleteJob(String id) => _call(() => _dio.delete('/jobs/$id'), (_) {});

  @override
  Future<NotebookCopy> notebook() =>
      _call(() => _dio.post('/notebook'), (d) => NotebookCopy.fromJson(_map(d)));

  @override
  Future<Job> importResults(String id, String file) =>
      _call(() => _dio.post('/jobs/$id/results', data: {'file': file}), (d) => Job.fromJson(_map(d)));

  @override
  Future<Job> locateOutput(String id, String file) =>
      _call(() => _dio.post('/jobs/$id/output', data: {'file': file}), (d) => Job.fromJson(_map(d)));


  @override
  Future<String> jobLog(String id) =>
      _call(() => _dio.get('/jobs/$id/log'), (d) => ((d as Map)['text'] as String?) ?? '');

  @override
  Future<Uint8List?> thumbnail(String id) async {
    try {
      final r = await _dio.get<List<int>>('/jobs/$id/thumbnail', options: Options(responseType: ResponseType.bytes));
      return r.data == null ? null : Uint8List.fromList(r.data!);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<SystemInfo> system() => _call(() => _dio.get('/system'), (d) => SystemInfo.fromJson(_map(d)));

  @override
  Future<ProviderTest> testProvider(String id) =>
      _call(() => _dio.post('/providers/$id/test'), (d) => ProviderTest.fromJson(_map(d)));

  @override
  Future<SignInState> colabSignIn({String? code}) => _call(
      () => _dio.post('/providers/colab/signin',
          data: {'code': ?code}, options: Options(receiveTimeout: const Duration(minutes: 3))),
      (d) => SignInState.fromJson(_map(d)));

  @override
  Future<SignInState> colabSignInState() => _call(() => _dio.get('/providers/colab/signin',
      options: Options(receiveTimeout: const Duration(minutes: 1))), (d) => SignInState.fromJson(_map(d)));

  @override
  Future<void> colabSignOut() => _call(() => _dio.delete('/providers/colab/signin'), (_) {});

  @override
  Future<List<StorageItem>> storage() => _call(() => _dio.get('/storage'),
      (d) => [for (final i in (_map(d)['items'] as List)) StorageItem.fromJson((i as Map).cast<String, dynamic>())]);

  @override
  Future<MediaInfo?> media(String id) async {
    try {
      return await _call(() => _dio.get('/jobs/$id/media'), (d) => MediaInfo.fromJson(_map(d)));
    } on ApiError catch (e) {
      if (e.code == 'no_output') return null;
      rethrow;
    }
  }

  @override
  Future<LinesInfo> lines(String id) => _call(() => _dio.get('/jobs/$id/lines'), (d) => LinesInfo.fromJson(_map(d)));

  @override
  Future<LinesInfo> patchLines(String id, List<Map<String, Object?>> changes) =>
      _call(() => _dio.patch('/jobs/$id/lines', data: {'lines': changes}), (d) => LinesInfo.fromJson(_map(d)));

  static List<NameInfo> _names(dynamic d) =>
      [for (final n in (_map(d)['names'] as List?) ?? const []) NameInfo.fromJson(_map(n))];

  @override
  Future<List<NameInfo>> names(String id) => _call(() => _dio.get('/jobs/$id/names'), _names);

  @override
  Future<List<NameInfo>> setNames(String id, Map<String, String?> say) => _call(
      () => _dio.patch('/jobs/$id/names', data: {
            'names': [for (final e in say.entries) {'name': e.key, 'say': e.value}],
          }),
      _names);

  @override
  Future<RedubEstimate> redubEstimate(String id, List<int> lineIds) => _call(
      () => _dio.get('/jobs/$id/redub', queryParameters: {'line_ids': lineIds.join(',')}),
      (d) => RedubEstimate.fromJson(_map(d)));

  @override
  Future<List<VoiceMatch>> lineVoices(String id, int line) => _call(() => _dio.get('/jobs/$id/lines/$line/voices'),
      (d) => [for (final m in (_map(d)['matches'] as List?) ?? const []) VoiceMatch.fromJson(_map(m))]);

  @override
  Future<AdaptedLine> adaptLine(String id, int line, String mode) => _call(
      () => _dio.post('/jobs/$id/lines/$line/adapt',
          data: {'mode': mode}, options: Options(receiveTimeout: const Duration(minutes: 2))),
      (d) => AdaptedLine.fromJson(_map(d)));

  @override
  Future<Described> describe(String id, String text, {double? atS}) => _call(
      () => _dio.post('/jobs/$id/describe',
          data: {'text': text, 'at_s': ?atS}, options: Options(receiveTimeout: const Duration(minutes: 2))),
      (d) => Described.fromJson(_map(d)));

  @override
  Future<AskAnswer> ask(String id, String text, {List<double>? range, double? atS, bool allowLower = false}) => _call(
      () => _dio.post('/jobs/$id/ask',
          data: {'text': text, 'range': ?range, 'at_s': ?atS, if (allowLower) 'allow_lower': true},
          options: Options(receiveTimeout: const Duration(minutes: 3))),
      (d) => AskAnswer.fromJson(_map(d)));

  @override
  Future<List<LineVersion>> lineVersions(String id, int line) => _call(() => _dio.get('/jobs/$id/lines/$line/versions'),
      (d) => [for (final v in (_map(d)['versions'] as List?) ?? const []) LineVersion.fromJson(_map(v))]);

  @override
  Future<Uint8List> versionAudio(String id, int line, int version) => _call(
      () => _dio.get<List<int>>('/jobs/$id/lines/$line/versions/$version/audio',
          options: Options(responseType: ResponseType.bytes)),
      (d) => Uint8List.fromList(d as List<int>));

  @override
  Future<ClarityCheck> clarity(String id, {List<int>? lineIds}) => _call(
      () => _dio.post('/jobs/$id/clarity',
          data: {'line_ids': ?lineIds}, options: Options(receiveTimeout: const Duration(minutes: 2))),
      (d) => ClarityCheck.fromJson(_map(d)));

  @override
  Future<ReviewWork> reviewWork(String id) => _call(() => _dio.get('/jobs/$id/review'), (d) => ReviewWork.fromJson(_map(d)));

  @override
  Future<ReviewWork> saveReviewWork(String id, Map<String, Object?> work) =>
      _call(() => _dio.put('/jobs/$id/review', data: work), (d) => ReviewWork.fromJson(_map(d)));

  @override
  Future<LinesInfo> revertLine(String id, int line, int version) =>
      _call(() => _dio.post('/jobs/$id/lines/$line/versions/$version/revert'), (d) => LinesInfo.fromJson(_map(d)));

  @override
  Future<Job> redub(String id, List<int> lineIds, {bool after = false}) => _call(
      () => _dio.post('/jobs/$id/redub', data: {'line_ids': lineIds, if (after) 'when': 'after'}),
      (d) => Job.fromJson(_map(d)));

  Future<Uint8List> _bytes(String path) => _call(
      () => _dio.get<List<int>>(path, options: Options(responseType: ResponseType.bytes)),
      (d) => Uint8List.fromList(d as List<int>));
  static List<SeriesName> _seriesNames(dynamic d) =>
      [for (final n in (_map(d)['names'] as List?) ?? const []) SeriesName.fromJson(_map(n))];

  @override
  Future<List<SeriesInfo>> listSeries() => _call(() => _dio.get('/series'),
      (d) => [for (final s in (_map(d)['series'] as List?) ?? const []) SeriesInfo.fromJson(_map(s))]);

  @override
  Future<SeriesGuess> guessSeries(String file) =>
      _call(() => _dio.post('/series/guess', data: {'file': file}), (d) => SeriesGuess.fromJson(_map(d)));

  @override
  Future<SourceInfo> sourceInfo(String file, {int? audioTrack, String? language, bool force = false}) => _call(
      () => _dio.post('/source',
          data: {
            'file': file,
            'audio_track': ?audioTrack,
            'language': ?language,
            if (force) 'force': true,
          },
          options: Options(receiveTimeout: const Duration(minutes: 5))),
      (d) => SourceInfo.fromJson(_map(d)));

  @override
  Future<Job> prepareAgain(String id) => _call(() => _dio.post('/jobs/$id/prepare'), (d) => Job.fromJson(_map(d)));

  @override
  Future<SeriesInfo> setSeriesKeep(String id, bool keep) =>
      _call(() => _dio.patch('/series/$id', data: {'keep': keep}), (d) => SeriesInfo.fromJson(_map(d)));

  @override
  Future<int> deleteSeries(String id) =>
      _call(() => _dio.delete('/series/$id'), (d) => (_map(d)['deleted_bytes'] as num).toInt());

  @override
  Future<SeriesVoices> seriesVoices(String id) =>
      _call(() => _dio.get('/series/$id/voices'), (d) => SeriesVoices.fromJson(_map(d)));

  @override
  Future<SeriesVoices> patchVoices(String id, Map<String, Object?> change) =>
      _call(() => _dio.patch('/series/$id/voices', data: change), (d) => SeriesVoices.fromJson(_map(d)));

  @override
  Future<Uint8List> voiceSample(String id, String character, {List<String>? clips}) =>
      _bytes('/series/$id/voices/${Uri.encodeComponent(character)}/sample'
          '${clips == null ? '' : '?clips=${Uri.encodeQueryComponent(clips.join(','))}'}');

  @override
  Future<VoiceAlternatives> voiceAlternatives(String id, String character) => _call(
      () => _dio.get('/series/$id/voices/${Uri.encodeComponent(character)}/alternatives'),
      (d) => VoiceAlternatives.fromJson(_map(d)));

  @override
  Future<Uint8List> clipAudio(String id, String clip) => _bytes('/series/$id/clips/$clip/audio');

  @override
  Future<List<SeriesName>> seriesNames(String id) => _call(() => _dio.get('/series/$id/names'), _seriesNames);

  @override
  Future<List<SeriesName>> setSeriesNames(String id, Map<String, String?> say) => _call(
      () => _dio.patch('/series/$id/names', data: {
            'names': [for (final e in say.entries) {'name': e.key, 'say': e.value}]
          }),
      _seriesNames);

  @override
  Future<int> cleanup(List<String> items) => _call(() => _dio.post('/storage/cleanup', data: {'items': items}),
      (d) => (_map(d)['freed_bytes'] as num).toInt());

  @override
  Future<GpuSettings> gpuSettings() => _call(() => _dio.get('/gpu/settings'), (d) => GpuSettings.fromJson(_map(d)));

  @override
  Future<GpuSettings> setGpuSettings({int? keepAfterMin, bool? warmupOnFix, String? colabPlan}) => _call(
      () => _dio.put('/gpu/settings', data: {
            'keep_after_min': ?keepAfterMin,
            'warmup_on_fix': ?warmupOnFix,
            'colab_plan': ?colabPlan,
          }),
      (d) => GpuSettings.fromJson(_map(d)));

  @override
  Future<GpuSettings> setEnvCache(String provider, bool on) => _call(
      () => _dio.put('/gpu/settings', data: {
            'env_cache': {provider: on}
          }),
      (d) => GpuSettings.fromJson(_map(d)));

  @override
  Future<GpuSettings> deleteEnvCache(String provider) =>
      _call(() => _dio.post('/gpu/cache/$provider/delete'), (d) => GpuSettings.fromJson(_map(d)));

  @override
  Future<String> warmup() =>
      _call(() => _dio.post('/gpu/warmup', data: {'gpu': 'colab'}), (d) => _map(d)['status'] as String? ?? '');

  @override
  Future<LlmInfo> llm() => _call(() => _dio.get('/llm'), (d) => LlmInfo.fromJson(_map(d)));

  @override
  Future<LlmInfo> setLlm({
    List<String>? order,
    Map<String, String?>? models,
    String? customUrl,
    String? customModel,
    String? fallback,
    int? askTimeoutMin,
  }) =>
      _call(
          () => _dio.put('/llm', data: {
                'ask_timeout_min': ?askTimeoutMin,
                'order': ?order,
                'models': ?models,
                if (customUrl != null || customModel != null) 'custom': {'url': customUrl, 'model': customModel},
                'fallback': ?fallback,
              }),
          (d) => LlmInfo.fromJson(_map(d)));

  @override
  Future<Job> llmChoice(String id, String choice, {String? provider}) => _call(
      () => _dio.post('/jobs/$id/llm-choice', data: {'choice': choice, 'provider': ?provider}),
      (d) => Job.fromJson(_map(d)));

  @override
  Future<ImproveOffer> improveOffer(String id) =>
      _call(() => _dio.get('/jobs/$id/improve'), (d) => ImproveOffer.fromJson(_map(d)));

  @override
  Future<Job> improve(String id) => _call(() => _dio.post('/jobs/$id/improve'), (d) => Job.fromJson(_map(d)));

  @override
  Future<RevoiceOffer> revoiceOffer(String id) =>
      _call(() => _dio.get('/jobs/$id/revoice'), (d) => RevoiceOffer.fromJson(_map(d)));

  @override
  Future<Job> revoice(String id) => _call(() => _dio.post('/jobs/$id/revoice'), (d) => Job.fromJson(_map(d)));

  @override
  Future<StyleInfo> seriesStyle(String seriesId, {String? name}) => _call(
      () => _dio.get('/series/$seriesId/style', queryParameters: {'name': ?name}),
      (d) => StyleInfo.fromJson(_map(d)));

  @override
  Future<StyleInfo> setSeriesStyle(String seriesId, TranslationStyle style, {String? name}) => _call(
      () => _dio.put('/series/$seriesId/style', data: {...style.toJson(), 'name': ?name}),
      (d) => StyleInfo.fromJson(_map(d)));

  @override
  Future<List<Job>> styleRedub(String seriesId, List<StyleRedub> jobs) => _call(
      () => _dio.post('/series/$seriesId/style/redub', data: {
            'jobs': [for (final j in jobs) {'job': j.job, 'line_ids': j.lineIds}],
          }),
      (d) => [for (final j in (_map(d)['jobs'] as List?) ?? const []) Job.fromJson(_map(j))]);

  @override
  Future<Explained> explain(String id) =>
      _call(() => _dio.post('/jobs/$id/explain'), (d) => Explained.fromJson(_map(d)));

  @override
  Future<List<LocalServer>> localLlms() => _call(() => _dio.get('/llm/local'),
      (d) => [for (final s in (_map(d)['servers'] as List?) ?? const []) LocalServer.fromJson(_map(s))]);

  @override
  Future<HealthInfo> health() => _call(() => _dio.get('/health'), (d) => HealthInfo.fromJson(_map(d)));

  @override
  Future<HealthInfo> repair(List<String> items) => _call(() => _dio.post('/repair', data: {'items': items},
      options: Options(receiveTimeout: const Duration(minutes: 5))), (d) => HealthInfo.fromJson(_map(d)));

  @override
  Future<LocalGpu> localGpu() => _call(() => _dio.get('/gpu/local'), (d) => LocalGpu.fromJson(_map(d)));

  @override
  Future<LocalGpu> installLocalGpu() =>
      _call(() => _dio.post('/gpu/local/install'), (d) => LocalGpu.fromJson(_map(d)));

  @override
  Future<LocalGpu> removeLocalGpu() => _call(() => _dio.delete('/gpu/local'), (d) => LocalGpu.fromJson(_map(d)));

  @override
  Future<List<VideoDraft>> drafts() => _call(() => _dio.get('/drafts'), _drafts);

  @override
  Future<List<VideoDraft>> putDrafts(List<VideoDraft> drafts) => _call(
      () => _dio.put('/drafts', data: {'drafts': [for (final d in drafts) d.toJson()]}), _drafts);

  static List<VideoDraft> _drafts(Object? d) => [
        for (final x in ((d as Map)['drafts'] as List?) ?? const []) VideoDraft.fromJson((x as Map).cast<String, dynamic>())
      ];

  @override
  Future<BatchEstimate> estimateVideos(List<EstimateRequest> videos, {String? gpu}) => _call(
      () => _dio.post('/estimate',
          data: {'videos': [for (final v in videos) v.toJson()], 'gpu': ?gpu},
          options: Options(receiveTimeout: const Duration(minutes: 5))),
      (d) => BatchEstimate.fromJson(_map(d)));

  @override
  Future<Preflight> preflight(String id) =>
      _call(() => _dio.get('/jobs/$id/preflight'), (d) => Preflight.fromJson(_map(d)));
}

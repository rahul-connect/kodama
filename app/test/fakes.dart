import 'dart:async';
import 'dart:typed_data';

import 'package:aidub_studio/core/api/engine_api.dart';
import 'package:aidub_studio/core/api/engine_events.dart';
import 'package:aidub_studio/core/api/models.dart';
import 'package:aidub_studio/core/platform/desktop.dart';
import 'package:aidub_studio/features/review/data/dub_player.dart';
import 'package:aidub_studio/features/settings/data/keys_store.dart';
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
        {'id': 'manual', 'status': 'ready', 'note': 'You run the notebook yourself; its GPU time is not tracked here.'},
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

  LinesInfo _lines() => LinesInfo.fromJson({
        'dubbed': true,
        'evaluated': true,
        'series': {'id': 's_hajime-no-ippo', 'name': 'Hajime no Ippo'},
        'characters': ['Kamogawa', 'Ippo', 'Aoki'],
        'speakers': speakersJson,
        'voices': voicesJson,
        'lines': lineJson,
      });

  @override
  Future<LinesInfo> lines(String id) async => _lines();

  @override
  Future<LinesInfo> patchLines(String id, List<Map<String, Object?>> changes) async {
    patches.add(changes);
    for (final c in changes) {
      final l = lineJson.firstWhere((x) => x['id'] == c['id']);
      const takeKeys = {'new_take', 'stronger_emotion', 'emotion_from', 'more_room'};
      for (final e in c.entries.where((e) => e.key != 'id')) {
        if (takeKeys.contains(e.key)) {
          l['take'] = {...((l['take'] as Map?) ?? const {}), e.key: e.value};
        } else {
          l[e.key] = e.value;
        }
      }
      l['pending'] = true;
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

  @override
  Future<List<LineVersion>> lineVersions(String id, int line) async =>
      [for (final v in versionJson[line] ?? const <Map<String, dynamic>>[]) LineVersion.fromJson(v)];

  @override
  Future<Uint8List> versionAudio(String id, int line, int version) async {
    quick.add('audio $line v$version');
    return Uint8List.fromList([82, 73, 70, 70]);
  }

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
  Future<Job> redub(String id, List<int> lineIds) async {
    redubs.add(lineIds);
    calls.add('redub $id');
    final j = jobs[id]!
      ..['state'] = 'queued'
      ..['running'] = true
      ..['eta'] = {'percent': 0, 'eta_s': 540, 'stage': 'queued'};
    return Job.fromJson(j);
  }
}

Map<String, dynamic> demoMedia() => {
      'file': '/Users/me/Movies/AI Dub Studio/Hajime_no_Ippo_sample [EN dub].mkv',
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
       'warnings': <String>[], 'heard': 'Four times, Erky.', 'versions': 1},
      {'id': 3, 'start': 12.0, 'end': 14.5, 'sub_text': 'Now, choose one.', 'dub_text': 'Now, choose one.',
       'character': 'Kamogawa', 'emotion': 'calm', 'skip': false, 'flags': ['too_long'],
       'warnings': ['needs rewrite: too long'], 'heard': null},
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
          output: '/Users/me/Movies/AI Dub Studio/Hajime_no_Ippo_sample [EN dub].mkv'),
      jobJson('j_part', 'partial', file: '/Users/me/Videos/Episode 02.mkv',
          output: '/Users/me/Movies/AI Dub Studio/Episode 02 [EN dub] (partial).mkv'),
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

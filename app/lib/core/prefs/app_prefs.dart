import 'dart:io';

import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:shared_preferences/shared_preferences.dart';

part 'app_prefs.g.dart';

/// Set in main() (and in tests) with an already-loaded instance.
@Riverpod(keepAlive: true)
SharedPreferences sharedPrefs(Ref ref) => throw UnimplementedError('override sharedPrefsProvider');

/// The GPU providers the app knows. `local` ("This computer", M7d) is offered only when the engine's hardware check
/// passes, and is in the order only when the user put it there.
const allGpuProviders = ['local', 'colab', 'kaggle', 'manual'];
const cloudGpuProviders = ['colab', 'kaggle', 'manual'];

/// New dubs go here by default.
String defaultOutputDir() => '${Platform.environment['HOME'] ?? ''}/Movies/Kodama';

/// Non-secret settings, remembered between runs. Keys are never here (see KeysStore).
class AppPrefs {
  const AppPrefs({
    required this.outputDir,
    this.gpuOrder = const ['colab', 'kaggle', 'manual'],
    this.quality = 'fast',
    this.setupDone = false,
    this.engineDir,
    this.uvPath,
    this.showAiHints = false,
    this.showNames = true,
    this.kaggleParallel = true,
    this.appearance = 'system',
  });

  /// Settings → General → Appearance: `system` (follows macOS, live) | `light` | `dark`.
  final String appearance;

  /// Settings → "Use Kaggle in parallel when the queue is long" (job option `kaggle_parallel`).
  final bool kaggleParallel;

  /// Settings → "Show AI quality hints in the list": a small neutral marker on lines the AI suggests checking
  /// (and on the timeline). Off: what the AI noticed is shown only in a line's Fix menu.
  final bool showAiHints;

  /// v1.0.5: the name column in Watch & review (every video; off hides names, Fix and Ask Kodama still work).
  final bool showNames;

  final String outputDir;

  /// GPU providers to use, in order: the first is the default, the rest are fallbacks.
  final List<String> gpuOrder;

  /// `fast | high`.
  final String quality;
  final bool setupDone;
  final String? engineDir;
  final String? uvPath;

  String get gpu => gpuOrder.isEmpty ? 'manual' : gpuOrder.first;

  /// M7d: no GPU provider is chosen: dubbing explains what to set up; "Only English subtitles" still works.
  bool get noGpu => gpuOrder.isEmpty;
  List<String> get fallback => gpuOrder.length > 1 ? gpuOrder.sublist(1) : const [];
}

@Riverpod(keepAlive: true)
class Prefs extends _$Prefs {
  static const _out = 'output_dir', _order = 'gpu_order', _q = 'quality', _done = 'setup_done';
  static const _dir = 'engine_dir', _uv = 'uv_path', _hints = 'show_ai_hints', _par = 'kaggle_parallel';
  static const _look = 'appearance';
  static const appearances = ['system', 'light', 'dark'];

  @override
  AppPrefs build() {
    final sp = ref.watch(sharedPrefsProvider);
    final order = sp.getStringList(_order)?.map((p) => p == 'local_nvidia' ? 'local' : p).where(allGpuProviders.contains).toList();
    final legacy = sp.getString('gpu_provider'); // M4a stored only the default
    return AppPrefs(
      outputDir: sp.getString(_out) ?? defaultOutputDir(),
      // M7d: may be empty (no GPU provider chosen)
      gpuOrder: order ??
          (legacy != null ? [legacy, ...cloudGpuProviders.where((p) => p != legacy)] : const ['colab', 'kaggle', 'manual']),
      quality: sp.getString(_q) ?? 'fast',
      setupDone: sp.getBool(_done) ?? false,
      engineDir: sp.getString(_dir),
      uvPath: sp.getString(_uv),
      showAiHints: sp.getBool(_hints) ?? false,
      showNames: sp.getBool('show_names') ?? true,
      kaggleParallel: sp.getBool(_par) ?? true,
      appearance: switch (sp.getString(_look)) { final a? when appearances.contains(a) => a, _ => 'system' },
    );
  }

  SharedPreferences get _sp => ref.read(sharedPrefsProvider);

  Future<void> setOutputDir(String dir) async {
    await _sp.setString(_out, dir);
    ref.invalidateSelf();
  }

  /// Make [gpu] the default; the others keep their order behind it.
  Future<void> setGpu(String gpu) => setGpuOrder([gpu, ...state.gpuOrder.where((p) => p != gpu)]);

  Future<void> setGpuOrder(List<String> order) async {
    await _sp.setStringList(_order, order);
    ref.invalidateSelf();
  }

  Future<void> setQuality(String q) async {
    await _sp.setString(_q, q);
    ref.invalidateSelf();
  }

  Future<void> setShowNames(bool v) async {
    await _sp.setBool('show_names', v);
    ref.invalidateSelf();
  }

  Future<void> setShowAiHints(bool v) async {
    await _sp.setBool(_hints, v);
    ref.invalidateSelf();
  }

  Future<void> setAppearance(String a) async {
    if (!appearances.contains(a)) return;
    await _sp.setString(_look, a);
    ref.invalidateSelf();
  }

  Future<void> setKaggleParallel(bool v) async {
    await _sp.setBool(_par, v);
    ref.invalidateSelf();
  }

  Future<void> setSetupDone(bool done) async {
    await _sp.setBool(_done, done);
    ref.invalidateSelf();
  }

  Future<void> setEngine({required String engineDir, required String uvPath}) async {
    await _sp.setString(_dir, engineDir.trim());
    await _sp.setString(_uv, uvPath.trim());
    ref.invalidateSelf();
  }

  int? get lastEnginePid => _sp.getInt('engine_pid');

  void rememberEnginePid(int? pid) => pid == null ? _sp.remove('engine_pid') : _sp.setInt('engine_pid', pid);
}

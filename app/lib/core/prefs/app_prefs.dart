import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:shared_preferences/shared_preferences.dart';

part 'app_prefs.g.dart';

/// Set in main() (and in tests) with an already-loaded instance.
@Riverpod(keepAlive: true)
SharedPreferences sharedPrefs(Ref ref) => throw UnimplementedError('override sharedPrefsProvider');

/// Non-secret settings, remembered between runs. Keys are never here (see KeysStore).
class AppPrefs {
  const AppPrefs({this.outputDir, this.gpu = 'colab', this.engineDir, this.uvPath});

  final String? outputDir;

  /// Default GPU provider for new jobs: `colab | kaggle | manual`.
  final String gpu;
  final String? engineDir;
  final String? uvPath;

  AppPrefs copyWith({String? outputDir, String? gpu, String? engineDir, String? uvPath}) => AppPrefs(
        outputDir: outputDir ?? this.outputDir,
        gpu: gpu ?? this.gpu,
        engineDir: engineDir ?? this.engineDir,
        uvPath: uvPath ?? this.uvPath,
      );
}

@Riverpod(keepAlive: true)
class Prefs extends _$Prefs {
  static const _out = 'output_dir', _gpu = 'gpu_provider', _dir = 'engine_dir', _uv = 'uv_path';

  @override
  AppPrefs build() {
    final sp = ref.watch(sharedPrefsProvider);
    return AppPrefs(
      outputDir: sp.getString(_out),
      gpu: sp.getString(_gpu) ?? 'colab',
      engineDir: sp.getString(_dir),
      uvPath: sp.getString(_uv),
    );
  }

  SharedPreferences get _sp => ref.read(sharedPrefsProvider);

  Future<void> setOutputDir(String dir) async {
    await _sp.setString(_out, dir);
    state = state.copyWith(outputDir: dir);
  }

  Future<void> setGpu(String gpu) async {
    await _sp.setString(_gpu, gpu);
    state = state.copyWith(gpu: gpu);
  }

  Future<void> setEngine({required String engineDir, required String uvPath}) async {
    await _sp.setString(_dir, engineDir.trim());
    await _sp.setString(_uv, uvPath.trim());
    state = AppPrefs(outputDir: state.outputDir, gpu: state.gpu, engineDir: engineDir.trim(), uvPath: uvPath.trim());
  }

  int? get lastEnginePid => _sp.getInt('engine_pid');

  void rememberEnginePid(int? pid) => pid == null ? _sp.remove('engine_pid') : _sp.setInt('engine_pid', pid);
}

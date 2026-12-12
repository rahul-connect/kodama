import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/prefs/app_prefs.dart';
import '../../settings/presentation/llm_section.dart' show llmInfoProvider;
import '../presentation/setup_wizard.dart' show systemInfoProvider;

/// Who is signed in to Colab (`GET /v1/providers/colab/signin`); null while unknown. Read again after a sign-in or
/// sign-out (`ref.invalidate`) and for every new engine.
final colabSignInProvider = FutureProvider<SignInState?>((ref) async {
  final api = ref.watch(engineApiProvider);
  if (api == null) return null;
  try {
    return await api.colabSignInState();
  } on ApiError {
    return null;
  }
});

/// v1.0.3: what still stops dubbing after "Skip for now": no language-model key, no GPU that can run (Colab signed
/// in, a Kaggle token, this computer's voice tools, or the manual notebook ticked). Empty = setup is complete.
class SetupGaps {
  const SetupGaps({this.llm = false, this.gpu = false, this.noGpuChosen = false});

  final bool llm, gpu;

  /// No way of making voices is ticked at all (the wizard's "How to dub" step), not only an account missing.
  final bool noGpuChosen;

  bool get complete => !llm && !gpu;

  /// "a language model key and a GPU account".
  String get missing => [if (llm) 'a language model key', if (gpu) 'a GPU account'].join(' and ');

  /// The wizard step to reopen at: How to dub (1) when nothing is ticked, else Keys and sign-in (2).
  int get firstStep => gpu && noGpuChosen ? 1 : 2;
}

/// The gaps, or null while the engine has not answered yet (no banner then: never a false alarm).
final setupGapsProvider = Provider<SetupGaps?>((ref) {
  final llm = ref.watch(llmInfoProvider).value;
  final sys = ref.watch(systemInfoProvider).value;
  final colab = ref.watch(colabSignInProvider);
  final order = ref.watch(prefsProvider).gpuOrder;
  if (llm == null || sys == null || colab.isLoading) return null;
  final scan = {for (final s in sys.gpuProviders) s.id: s};
  bool runs(String id) => switch (id) {
    'manual' => true,
    'local' => sys.localGpu?.state == 'ready',
    // unknown (the engine could not ask the Colab tool): not counted as missing
    'colab' => colab.value == null || colab.value!.state == 'signed_in',
    _ => scan[id]?.status == 'ready',
  };
  return SetupGaps(llm: !llm.anyReady, gpu: !order.any(runs), noGpuChosen: order.isEmpty);
});

/// "Connected" for the usage numbers: Colab signed in, Kaggle's token found (v1.0.3: nothing shown before).
bool gpuConnected(String id, {ProviderStatus? scan, SignInState? colab}) => switch (id) {
  'colab' => colab?.state == 'signed_in',
  'kaggle' => scan?.status == 'ready',
  _ => false,
};

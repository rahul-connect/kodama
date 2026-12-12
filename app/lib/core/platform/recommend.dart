import '../api/models.dart';
import 'words.dart';

/// M7d: what the setup wizard suggests for this computer, from the engine's hardware check (`GET /v1/system`):
/// the GPU order and the kind of language model, each with a plain sentence why. Only a suggestion: the wizard
/// applies it once on the first run and everything stays changeable (Settings).
class Recommendation {
  const Recommendation({
    required this.gpuOrder,
    required this.gpuWhy,
    required this.llmPlan,
    required this.llmWhy,
    required this.localOffered,
    this.localReason,
    required this.localLlmOk,
    this.localLlmReason,
  });

  /// The suggested GPU order (first = default, the rest fallbacks). "This computer" is first only when it is
  /// the best choice (an NVIDIA card); on Apple silicon it is offered but not put in the order (slow).
  final List<String> gpuOrder;
  final String gpuWhy;

  /// free | keys | local (the wizard's language-model choice).
  final String llmPlan;
  final String llmWhy;

  /// "This computer" may be chosen as a GPU; otherwise [localReason] says why not (one line).
  final bool localOffered;
  final String? localReason;

  /// A language model on this computer is worth offering (enough memory); otherwise [localLlmReason].
  final bool localLlmOk;
  final String? localLlmReason;

  String get best => gpuOrder.isEmpty ? 'manual' : gpuOrder.first;
}

Recommendation recommend(SystemInfo? sys) {
  final lg = sys?.localGpu;
  final c = PlatformWords.thisComputer; // "this Mac" / "this PC"
  final ram = sys?.ramGb ?? 0;
  final nvidia = lg?.kind == 'cuda';
  final vram = nvidia ? (lg?.memoryGb ?? 0) : 0.0;
  final (order, why) = switch (lg) {
    LocalGpu(ok: true, kind: 'cuda') => (
        const ['local', 'colab'],
        'Your ${lg.name ?? 'NVIDIA card'} can make the voices on $c: no waiting for a cloud GPU and no quota. '
            'Colab stays as a backup; add a Kaggle token for another.'
      ),
    LocalGpu(ok: true) => (
        const ['colab'],
        'Google Colab is suggested: it is free to start and much faster. ${_cap(c)} could also make the voices '
            'itself, but slowly (experimental); you can add it to the list.'
      ),
    _ => (
        const ['colab'],
        'Google Colab is suggested: free to start, fully automatic, in your own Google account. A Kaggle token '
            '(next step) adds Kaggle as a backup.'
      ),
  };
  final localLlmOk = vram >= 8 || ram >= 16;
  return Recommendation(
    gpuOrder: order,
    gpuWhy: why,
    localOffered: lg?.ok ?? false,
    localReason: lg == null || lg.ok ? null : lg.reason,
    llmPlan: 'free',
    llmWhy: localLlmOk
        ? 'Suggested: free keys from Google (Gemini) and Groq write the best script. ${_cap(c)} could also run a '
            'model itself (Ollama or LM Studio): private, but the script is noticeably worse.'
        : 'Suggested: free keys from Google (Gemini) and Groq write the best script, with nothing to install on $c.',
    localLlmOk: localLlmOk,
    localLlmReason: localLlmOk
        ? null
        : 'Needs 16 GB of memory for a useful model; $c has ${ram > 0 ? '$ram GB' : 'less'}.',
  );
}

String _cap(String s) => s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';

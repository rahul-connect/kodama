import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/platform/words.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
import '../../../core/ui/near_tooltip.dart';
import '../../../core/ui/tick_box.dart';
import '../application/key_handover.dart';
import '../data/keys_store.dart';
import 'provider_widgets.dart';

/// M7d `GET /v1/llm` (refreshed when keys change).
final llmInfoProvider = FutureProvider.autoDispose<LlmInfo?>((ref) async {
  final api = ref.watch(engineApiProvider);
  ref.watch(keyHandoverProvider);
  return api?.llm();
});

/// M7d `GET /v1/llm/local`: Ollama / LM Studio running on this computer.
final localLlmsProvider = FutureProvider.autoDispose<List<LocalServer>>((ref) async {
  final api = ref.watch(engineApiProvider);
  try {
    return await api?.localLlms() ?? const [];
  } on ApiError {
    return const [];
  }
});

/// "Language models": which providers write the English script, in the user's order. Only one is needed. Each
/// row: on/off, plain description, free-tier limits, its key (or server address + model), Test, move up.
/// Settings shows the set-up providers (ticked ones in order, badges 1st / 2nd / 3rd) and "Add another provider";
/// a provider without a key is never ticked. A pasted key is saved once its Test works, and the provider joins the
/// order. The wizard ([compact]) lists every provider. [keys] are the key fields of the screen.
class LlmSection extends ConsumerStatefulWidget {
  const LlmSection({super.key, required this.keys, this.compact = false, this.only});

  /// The wizard's "Free cloud models": only these rows (plus any already set up); the others sit behind
  /// "Add another provider", as in Settings.
  final List<String>? only;

  final Map<String, TextEditingController> keys;

  /// The wizard: providers that are off show only their name line.
  final bool compact;

  @override
  ConsumerState<LlmSection> createState() => _LlmSectionState();
}

class _LlmSectionState extends ConsumerState<LlmSection> {
  final _url = TextEditingController();
  final _model = TextEditingController();
  bool _filled = false;
  String? _error;
  final Set<String> _adding = {}; // providers opened from "Add another provider"

  /// A key (or server) of [id] works: it joins the order (at the end) if it is not in it.
  Future<void> _joined(String id) async {
    final order = ref.read(llmInfoProvider).value?.order ?? const <String>[];
    if (!order.contains(id)) await _set(order: [...order, id]);
    if (mounted) setState(() => _adding.remove(id));
  }

  @override
  void dispose() {
    _url.dispose();
    _model.dispose();
    super.dispose();
  }

  Future<void> _set({List<String>? order, String? url, String? model, String? fallback, int? askTimeout}) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      await api.setLlm(
          order: order, customUrl: url, customModel: model, fallback: fallback, askTimeoutMin: askTimeout);
      setState(() => _error = null);
    } on ApiError catch (e) {
      setState(() => _error = '${e.message} ${e.action}');
    }
    ref.invalidate(llmInfoProvider);
  }

  Future<void> _useLocal(LlmInfo info, LocalServer s) async {
    final model = s.models.isNotEmpty ? s.models.first : '';
    _url.text = s.url;
    _model.text = model;
    // the local server joins at the end: a cloud model stays first when there is one
    await _set(order: [...info.order.where((k) => k != 'custom'), 'custom'], url: s.url, model: model);
  }

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final info = ref.watch(llmInfoProvider).value;
    if (info == null) {
      return Text(
        ref.watch(engineApiProvider) == null ? 'Shown when the engine is running.' : 'Loading…',
        style: t.caption1,
      );
    }
    if (!_filled) {
      _filled = true;
      _url.text = info.customUrl ?? '';
      _model.text = info.customModel ?? '';
    }
    final custom = info.byId('custom');
    final local = ref.watch(localLlmsProvider).value ?? const [];
    final offerLocal = [
      for (final s in local)
        if (!(custom?.ready ?? false) || info.customUrl != s.url) s,
    ];
    final on = [for (final id in info.order) ?info.byId(id)];
    final off = [
      for (final p in info.providers)
        if (!info.order.contains(p.id)) p,
    ];
    final used = [for (final p in on) if (p.configured) p]; // Settings: ticked = in the order and set up
    final rest = [for (final p in info.providers) if (!used.contains(p)) p];
    return Column(
      key: const Key('llm-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'They write the English script and translate. You need only one; when one isn\'t answering or its free limit is used up, '
          'the next one in the list is used.',
          style: t.caption1,
        ),
        const SizedBox(height: 8),
        if (!info.anyReady)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: WarningLine(
              'No language model is set up yet: dubbing needs one. Gemini and Groq give free keys; '
              'Ollama runs models on this computer.',
              key: Key('llm-none'),
            ),
          ),
        for (final s in offerLocal)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '${s.name} is running on this computer'
                  '${s.models.isEmpty ? '' : ' (${s.models.take(3).join(', ')})'}.',
                  style: t.body,
                ),
                AppButton(
                  key: Key('use-local-${s.id}'),
                  controlSize: ControlSize.small,
                  secondary: true,
                  onPressed: () => _useLocal(info, s),
                  child: const Text('Use it'),
                ),
              ],
            ),
          ),
        if (widget.compact && widget.only != null) ...[
          for (final (i, p) in on.indexed)
            if (_shown(p)) _row(t, info, p, i),
          for (final p in off)
            if (_shown(p)) _row(t, info, p, null),
          _addAnother(t, [for (final p in [...on, ...off]) if (!_shown(p)) p]),
        ] else if (widget.compact) ...[
          for (final (i, p) in on.indexed) _row(t, info, p, i),
          for (final p in off) _row(t, info, p, null),
        ] else ...[
          for (final (i, p) in used.indexed) _row(t, info, p, i),
          for (final p in rest)
            if (p.configured || _adding.contains(p.id)) _row(t, info, p, null),
          _addAnother(t, [for (final p in rest) if (!p.configured && !_adding.contains(p.id)) p]),
          _fallback(t, info),
        ],
        if (_error != null) ErrorLine(_error!),
      ],
    );
  }

  /// M7e: "When the best model isn't available" (writing the dub script; other steps use any model).
  Widget _fallback(MacosTypography t, LlmInfo info) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text("When the best model isn't available:", style: t.body),
                MenuPick<String>(
                  key: const Key('llm-fallback'),
                  icon: CupertinoIcons.arrow_branch,
                  tooltip: 'What a dub does when your best language model isn\'t answering or its free limit is used up',
                  value: info.fallback,
                  items: fallbackChoices,
                  onChanged: (v) => _set(fallback: v),
                ),
                if (info.fallback == 'ask')
                  MenuPick<int>(
                    key: const Key('llm-ask-timeout'),
                    icon: CupertinoIcons.timer,
                    tooltip: 'How long Kodama waits for your answer before it continues with the next model',
                    value: askTimeouts.containsKey(info.askTimeoutMin) ? info.askTimeoutMin : 5,
                    items: askTimeouts,
                    onChanged: (v) => _set(askTimeout: v),
                  ),
              ],
            ),
            Text(
              'Only for writing the script and translating; naming speakers and checks use any model. '
              'Lines written by a lower-grade model can be improved later.',
              style: t.caption1.copyWith(color: Brand.grey),
            ),
          ],
        ),
      );

  bool _shown(LlmProvider p) => widget.only!.contains(p.id) || p.configured || _adding.contains(p.id);

  /// "Add another provider": the providers that are not set up, one button each; picking one opens its row.
  Widget _addAnother(MacosTypography t, List<LlmProvider> more) {
    if (more.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Wrap(
        key: const Key('llm-add'),
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('Add another provider:', style: t.body),
          for (final p in more)
            AppButton(
              key: Key('llm-add-${p.id}'),
              controlSize: ControlSize.small,
              secondary: true,
              onPressed: () => setState(() => _adding.add(p.id)),
              child: Text(p.label),
            ),
        ],
      ),
    );
  }

  Widget _row(MacosTypography t, LlmInfo info, LlmProvider p, int? position) {
    final inOrder = info.order.contains(p.id);
    // a provider without a key is never ticked (Settings); the wizard ticks what the user chose
    final isOn = widget.compact ? position != null : position != null && p.configured;
    final showSetup = widget.compact ? position != null : (isOn || _adding.contains(p.id) || (inOrder && !p.configured));
    final order = info.order;
    return Container(
      key: Key('llm-row-${p.id}'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        border: Border.all(color: MacosTheme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: TickBox(
                  key: Key('llm-on-${p.id}'),
                  semanticLabel: 'Use ${p.label}',
                  value: isOn,
                  onChanged: (v) {
                    if (v && !p.configured && !widget.compact) setState(() => _adding.add(p.id));
                    _set(order: v ? [...order.where((x) => x != p.id), p.id] : order.where((x) => x != p.id).toList());
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(p.label, style: t.headline),
                        Badge(p.free ? 'Free' : 'Paid', Brand.grey),
                        if (p.grade != null)
                          NearTooltip(
                            message: p.gradeTested
                                ? 'Script quality in our tests'
                                : 'Script quality expected for this kind of model (not tested by us yet)',
                            child: Badge(
                              p.gradeTested ? '${gradeLabel(p.grade)} quality' : 'Not rated yet',
                              Brand.grey,
                              key: Key('llm-grade-${p.id}'),
                            ),
                          ),
                        if (isOn && p.configured)
                          Badge(ordinal(position + 1), Brand.grey, key: Key('llm-role-${p.id}')),
                        if (inOrder && !p.configured)
                          Badge(
                            p.id == 'custom' ? 'Not set up' : 'No key',
                            Brand.warning,
                            key: Key('llm-role-${p.id}'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(p.description, style: t.caption1),
                    if (!widget.compact || isOn) ...[
                      if (p.limitsText != null)
                        Text(
                          p.limitsText!,
                          key: Key('llm-limits-${p.id}'),
                          style: t.caption1.copyWith(color: Brand.grey),
                        ),
                      if (p.outUntil != null)
                        WarningLine(
                          'Out of free requests until ${_clock(p.outUntil!)}; the next one is used meanwhile.',
                        ),
                      if (p.qualityNote != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: WarningLine(p.qualityNote!, key: Key('llm-quality-${p.id}')),
                        ),
                    ],
                  ],
                ),
              ),
              if (isOn && position > 0)
                IconBtn(
                  key: Key('llm-up-${p.id}'),
                  tooltip: 'Use this one earlier',
                  controlSize: ControlSize.small,
                  icon: CupertinoIcons.arrow_up,
                  onPressed: () => _set(order: _earlier(info, p.id)),
                ),
            ],
          ),
          if (showSetup) ...[
            const SizedBox(height: 8),
            if (p.id == 'custom')
              _customFields(t)
            else if (widget.keys[p.keyName] case final c?)
              KeyRow(
                name: p.keyName,
                controller: c,
                hint: p.site == null ? null : 'paste the key from ${p.site}',
                onSaved: () => _joined(p.id),
                onRemove: () async {
                  await ref.read(keysStoreProvider).write(p.keyName, null);
                  ref.invalidate(keyHandoverProvider);
                },
              ),
          ],
        ],
      ),
    );
  }

  /// [id] swaps places with the shown provider before it (Settings skips the ones without a key).
  List<String> _earlier(LlmInfo info, String id) {
    final o = [...info.order];
    final i = o.indexOf(id);
    var j = i - 1;
    while (j >= 0 && !widget.compact && !(info.byId(o[j])?.configured ?? false)) {
      j--;
    }
    if (j < 0) return o;
    o[i] = o[j];
    o[j] = id;
    return o;
  }

  Widget _customFields(MacosTypography t) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 300,
              child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, 
                key: const Key('custom-url'),
                controller: _url,
                placeholder: 'http://127.0.0.1:11434/v1',
              ),
            ),
            SizedBox(
              width: 180,
              child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, 
                key: const Key('custom-model'),
                controller: _model,
                placeholder: 'model, e.g. qwen3:8b',
              ),
            ),
            AppButton(
              key: const Key('custom-save'),
              controlSize: ControlSize.regular,
              onPressed: () => _set(url: _url.text.trim(), model: _model.text.trim()),
              child: const Text('Save'),
            ),
            TestButton(
              'custom',
              beforeTest: () => _set(url: _url.text.trim(), model: _model.text.trim()),
              afterTest: (ok) async {
                if (ok) await _joined('custom');
              },
            ),
          ],
        ),
        const TestResultLine('custom'),
        if (widget.keys['custom'] case final c?) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: 300,
                child: MacosTextField(decoration: Brand.field, placeholderStyle: Brand.placeholder, 
                  key: const Key('key-custom'),
                  controller: c,
                  obscureText: true,
                  placeholder: 'key (only if the server needs one)',
                ),
              ),
              const KeyBadge('custom'),
            ],
          ),
        ],
      ],
    ),
  );

  static String _clock(DateTime d) {
    final l = d.toLocal();
    final now = DateTime.now();
    final hm = '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
    return l.day == now.day ? hm : 'tomorrow $hm';
  }
}

/// M7e: the choices of "When the best model isn't available".
const fallbackChoices = {
  'ask': 'Ask me, then continue',
  'wait': 'Wait for it',
  'continue': 'Continue with the next in my list',
};

/// v1.0.4: how long "Ask me, then continue" waits for an answer.
const askTimeouts = {1: 'after 1 minute', 5: 'after 5 minutes', 15: 'after 15 minutes'};

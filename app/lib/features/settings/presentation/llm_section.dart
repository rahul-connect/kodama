import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/api/models.dart';
import '../../../core/engine/engine_providers.dart';
import '../../../core/ui/app_button.dart';
import '../../../core/ui/brand.dart';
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
/// [keys] are the key fields of the screen (saved by its own Save button, or by Test).
class LlmSection extends ConsumerStatefulWidget {
  const LlmSection({super.key, required this.keys, this.compact = false});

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

  @override
  void dispose() {
    _url.dispose();
    _model.dispose();
    super.dispose();
  }

  Future<void> _set({List<String>? order, String? url, String? model}) async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    try {
      await api.setLlm(order: order, customUrl: url, customModel: model);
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
    return Column(
      key: const Key('llm-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'They write the English script and translate. You need only one; when it is busy or out of free requests, '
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
        for (final (i, p) in on.indexed) _row(t, info, p, i),
        for (final p in off) _row(t, info, p, null),
        if (_error != null) ErrorLine(_error!),
      ],
    );
  }

  Widget _row(MacosTypography t, LlmInfo info, LlmProvider p, int? position) {
    final isOn = position != null;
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
                  onChanged: (v) => _set(order: v ? [...order, p.id] : order.where((x) => x != p.id).toList()),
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
                        Badge(p.free ? 'Free' : 'Paid', CupertinoColors.systemGrey),
                        if (isOn && p.configured)
                          Badge(
                            position == 0 ? 'Used first' : 'Then ${position + 1}.',
                            CupertinoColors.systemGrey,
                            key: Key('llm-role-${p.id}'),
                          ),
                        if (isOn && !p.configured)
                          Badge(
                            p.id == 'custom' ? 'Not set up' : 'No key',
                            CupertinoColors.systemOrange,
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
                          style: t.caption1.copyWith(color: CupertinoColors.systemGrey),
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
                MacosTooltip(
                  message: 'Use this one earlier',
                  child: MacosIconButton(
                    key: Key('llm-up-${p.id}'),
                    icon: const MacosIcon(CupertinoIcons.arrow_up, size: 14),
                    onPressed: () => _set(
                      order: [...order]
                        ..removeAt(position)
                        ..insert(position - 1, p.id),
                    ),
                  ),
                ),
            ],
          ),
          if (isOn) ...[
            const SizedBox(height: 8),
            if (p.id == 'custom')
              _customFields(t)
            else if (widget.keys[p.keyName] case final c?)
              KeyRow(
                name: p.keyName,
                controller: c,
                hint: p.site == null ? null : 'paste the key from ${p.site}',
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
              child: MacosTextField(
                key: const Key('custom-url'),
                controller: _url,
                placeholder: 'http://127.0.0.1:11434/v1',
              ),
            ),
            SizedBox(
              width: 180,
              child: MacosTextField(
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
                child: MacosTextField(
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

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/api/models.dart';
import '../../core/engine/engine_providers.dart';
import '../../core/ui/app_button.dart';
import '../../core/ui/brand.dart';

/// The three style choices in the app's words.
const honorificChoices = {'drop': 'Drop them ("Ippo")', 'keep': 'Keep them ("Ippo-san")'};
const registerChoices = {'casual': 'Casual', 'formal': 'Formal'};
const languageChoices = {'mild': 'Mild', 'strong': 'Strong'};

/// M7e: a series' translation style (honorifics, casual / formal English, mild / strong language), from the series
/// line of the add-video card. Saving never re-dubs: when finished episodes would change, the sheet offers the
/// re-dub of only those lines with its estimate, and the user decides.
Future<void> showStyleSheet(BuildContext context, WidgetRef ref, String series) async {
  final api = ref.read(engineApiProvider);
  if (api == null) return;
  final id = seriesIdOf(series);
  StyleInfo info;
  try {
    info = await api.seriesStyle(id, name: series);
  } on ApiError {
    info = StyleInfo(seriesId: id, seriesName: series, style: const TranslationStyle());
  }
  if (!context.mounted) return;
  await showMacosSheet<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => MacosSheet(
      child: Padding(padding: const EdgeInsets.all(24), child: StyleForm(info: info, name: series)),
    ),
  );
}

class StyleForm extends ConsumerStatefulWidget {
  const StyleForm({super.key, required this.info, required this.name});

  final StyleInfo info;
  final String name;

  @override
  ConsumerState<StyleForm> createState() => _StyleFormState();
}

class _StyleFormState extends ConsumerState<StyleForm> {
  late TranslationStyle _style = widget.info.style;
  StyleInfo? _saved; // after Save: what a re-dub would change
  String? _error;
  bool _busy = false;

  Future<void> _save() async {
    final api = ref.read(engineApiProvider);
    if (api == null) return;
    setState(() => _busy = true);
    try {
      final out = await api.setSeriesStyle(widget.info.seriesId, _style, name: widget.name);
      if (!mounted) return;
      if (out.redub.isEmpty) {
        Navigator.of(context).pop();
        return;
      }
      setState(() => _saved = out);
    } on ApiError catch (e) {
      setState(() => _error = '${e.message} ${e.action}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _redub() async {
    final api = ref.read(engineApiProvider);
    final s = _saved;
    if (api == null || s == null) return;
    setState(() => _busy = true);
    try {
      await api.styleRedub(s.seriesId, s.redub);
      if (mounted) Navigator.of(context).pop();
    } on ApiError catch (e) {
      setState(() {
        _error = '${e.message} ${e.action}';
        _busy = false;
      });
    }
  }

  Widget _row(MacosTypography t, String label, String help, Map<String, String> items, String value, Key key,
          ValueChanged<String> set) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(width: 150, child: Text(label, style: t.headline)),
                MacosPopupButton<String>(
                  key: key,
                  value: value,
                  onChanged: _saved != null ? null : (v) => v == null ? null : setState(() => set(v)),
                  items: [for (final e in items.entries) MacosPopupMenuItem(value: e.key, child: Text(e.value))],
                ),
              ],
            ),
            Text(help, style: t.caption1.copyWith(color: CupertinoColors.systemGrey)),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    final s = _saved;
    return SingleChildScrollView(
      child: Column(
        key: const Key('style-form'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Translation style · ${widget.name}', style: t.title2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 6),
          Text('How the English script is written for every episode of this series.', style: t.body),
          const SizedBox(height: 16),
          _row(t, 'Honorifics', 'Japanese name endings like -san, -kun, -senpai.', honorificChoices,
              _style.honorifics, const Key('style-honorifics'), (v) => _style = _style.copyWith(honorifics: v)),
          _row(t, 'English', 'Everyday spoken English, or polite and formal.', registerChoices, _style.register,
              const Key('style-register'), (v) => _style = _style.copyWith(register: v)),
          _row(t, 'Strong language', 'Mild keeps swearing light; strong allows it where a character would.',
              languageChoices, _style.language, const Key('style-language'),
              (v) => _style = _style.copyWith(language: v)),
          if (s != null) ...[
            Container(
              key: const Key('style-redub-offer'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Brand.card(context),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: MacosTheme.of(context).dividerColor),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Saved. New dubs use it. Re-dub ${s.lines} line${s.lines == 1 ? '' : 's'} in '
                    '${s.redub.length} finished episode${s.redub.length == 1 ? '' : 's'} so they match? '
                    '${_minutes(s.seconds)}',
                    key: const Key('style-redub-text'),
                    style: t.body,
                  ),
                  const SizedBox(height: 4),
                  for (final r in s.redub)
                    Text('${r.title}: ${r.lineIds.length} lines${r.estimate == null ? '' : ' · ${r.estimate!.summary}'}',
                        style: t.caption1),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (_error != null) ErrorLine(_error!),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (s == null) ...[
                AppButton(
                  key: const Key('style-cancel'),
                  secondary: true,
                  controlSize: ControlSize.large,
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Cancel'),
                ),
                AppButton(
                  key: const Key('style-save'),
                  controlSize: ControlSize.large,
                  onPressed: _busy || _style == widget.info.style ? null : _save,
                  child: const Text('Save'),
                ),
              ] else ...[
                AppButton(
                  key: const Key('style-not-now'),
                  secondary: true,
                  controlSize: ControlSize.large,
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Not now'),
                ),
                AppButton(
                  key: const Key('style-redub'),
                  controlSize: ControlSize.large,
                  onPressed: _busy ? null : _redub,
                  child: Text('Re-dub ${s.lines} line${s.lines == 1 ? '' : 's'}'),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

String _minutes(int s) => s <= 0 ? '' : 'About ${(s / 60).ceil()} min on the GPU.';

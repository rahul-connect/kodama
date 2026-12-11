import 'package:flutter/material.dart' show Dialog;
import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import 'brand.dart';

/// The app's alert dialog: macos_ui's [MacosAlertDialog] in light (unchanged), and the same layout on Kodama's dark
/// surfaces in dark (macos_ui paints its own grey there). Same parameters; show it with `showMacosAlertDialog`.
class AppAlertDialog extends StatelessWidget {
  const AppAlertDialog({
    super.key,
    required this.appIcon,
    required this.title,
    required this.message,
    required this.primaryButton,
    this.secondaryButton,
    this.horizontalActions = true,
    this.suppress,
  });

  final Widget appIcon;
  final Widget title;
  final Widget message;
  final PushButton primaryButton;
  final PushButton? secondaryButton;
  final bool? horizontalActions;
  final Widget? suppress;

  static const _radius = BorderRadius.all(Radius.circular(12.0));

  @override
  Widget build(BuildContext context) {
    if (!MacosTheme.brightnessOf(context).isDark) {
      return MacosAlertDialog(
          appIcon: appIcon,
          title: title,
          message: message,
          primaryButton: primaryButton,
          secondaryButton: secondaryButton,
          horizontalActions: horizontalActions,
          suppress: suppress);
    }
    final t = MacosTheme.of(context).typography;
    Widget row(Widget b) => Row(children: [Expanded(child: b)]);
    return Dialog(
      backgroundColor: Brand.darkCard,
      shape: const RoundedRectangleBorder(borderRadius: _radius),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16.0),
        decoration: BoxDecoration(border: Border.all(color: Brand.darkBorder), borderRadius: _radius),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 260, maxWidth: 260),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const SizedBox(height: 20),
            ConstrainedBox(constraints: const BoxConstraints(maxHeight: 64, maxWidth: 64), child: appIcon),
            const SizedBox(height: 16),
            DefaultTextStyle(style: t.headline, textAlign: TextAlign.center, child: title),
            const SizedBox(height: 10),
            DefaultTextStyle(style: t.headline, textAlign: TextAlign.center, child: message),
            const SizedBox(height: 16),
            if (secondaryButton == null)
              row(primaryButton)
            else if (horizontalActions ?? true)
              Row(children: [
                Expanded(child: secondaryButton!),
                const SizedBox(width: 8.0),
                Expanded(child: primaryButton),
              ])
            else
              Column(mainAxisSize: MainAxisSize.min, children: [
                row(primaryButton),
                const SizedBox(height: 8.0),
                row(secondaryButton!),
              ]),
            if (suppress != null) ...[
              const SizedBox(height: 16),
              DefaultTextStyle(style: t.headline, child: suppress!),
            ],
            const SizedBox(height: 16),
          ]),
        ),
      ),
    );
  }
}

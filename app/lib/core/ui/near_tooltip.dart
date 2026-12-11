import 'dart:async';
import 'brand.dart';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

/// A tooltip right next to its control (M8b): above it, centred on it, and kept inside the window (anchored to
/// the control's right edge near the right side, its left edge near the left side); below it when there is no
/// room above. macos_ui's tooltip follows the mouse and starts half its own width to the right of it, so a
/// tooltip of a small icon button could appear far from the button.
class NearTooltip extends StatefulWidget {
  const NearTooltip({super.key, required this.message, required this.child});

  final String message;
  final Widget child;

  static const delay = Duration(milliseconds: 500);

  @override
  State<NearTooltip> createState() => _NearTooltipState();
}

class _NearTooltipState extends State<NearTooltip> {
  final _link = LayerLink();
  final _portal = OverlayPortalController();
  Timer? _timer;
  Alignment _target = Alignment.topCenter, _follower = Alignment.bottomCenter;
  Offset _gap = const Offset(0, -4);

  void _enter() {
    _timer?.cancel();
    _timer = Timer(NearTooltip.delay, _show);
  }

  void _show() {
    if (!mounted || widget.message.isEmpty) return;
    final box = context.findRenderObject() as RenderBox?;
    final window = MediaQuery.maybeSizeOf(context);
    if (box != null && box.hasSize && window != null) {
      final at = box.localToGlobal(Offset.zero);
      final above = at.dy > 34;
      final x = at.dx + box.size.width / 2;
      final h = x > window.width * 0.75 ? 1.0 : x < window.width * 0.25 ? -1.0 : 0.0;
      _target = Alignment(h, above ? -1 : 1);
      _follower = Alignment(h, above ? 1 : -1);
      _gap = Offset(0, above ? -4 : 4);
    }
    setState(() {});
    _portal.show();
  }

  void _hide() {
    _timer?.cancel();
    if (_portal.isShowing) _portal.hide();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = MacosTheme.brightnessOf(context) == Brightness.dark;
    return CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: (context) => Positioned(
          left: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: _link,
            targetAnchor: _target,
            followerAnchor: _follower,
            offset: _gap,
            child: IgnorePointer(
              child: Container(
                key: const Key('near-tooltip'),
                constraints: const BoxConstraints(maxWidth: 320),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: dark ? Brand.darkCard : const Color(0xF2FFFFFF),
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: dark ? Brand.darkBorder : const Color(0x33000000), width: dark ? 1 : 0.5),
                  boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 6, offset: Offset(0, 2))],
                ),
                child: Text(widget.message,
                    style: TextStyle(fontSize: 11, color: dark ? Brand.darkText : const Color(0xFF1D1D1F))),
              ),
            ),
          ),
        ),
        child: MouseRegion(
          onEnter: (_) => _enter(),
          onExit: (_) => _hide(),
          child: Listener(onPointerDown: (_) => _hide(), child: widget.child),
        ),
      ),
    );
  }
}

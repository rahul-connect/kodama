import 'package:flutter/cupertino.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import '../core/ui/brand.dart';
import '../features/shell/choice_banner.dart';
import '../features/shell/engine_banner.dart';

/// The window: a sidebar (Kodama header, Library, Settings, engine status) and the current page.
class AppShell extends StatelessWidget {
  const AppShell({super.key, required this.location, required this.child});

  final String location;
  final Widget child;

  static const pages = ['/library', '/settings'];

  @override
  Widget build(BuildContext context) {
    final index = pages.indexWhere(location.startsWith).clamp(0, pages.length - 1);
    // Vermilion only on the selected item's icon, over a subtle tint; the others stay grey.
    MacosIcon icon(IconData d, int i) =>
        MacosIcon(d, color: i == index ? Brand.vermilion : Brand.grey);
    return MacosWindow(
      sidebar: Sidebar(
        minWidth: 200,
        // dark: a little darker than the window (light keeps the system sidebar)
        decoration: Brand.isDark ? const BoxDecoration(color: Brand.darkSidebar) : null,
        top: const SidebarHeader(),
        builder: (context, scroll) => SidebarItems(
          scrollController: scroll,
          currentIndex: index,
          onChanged: (i) => context.go(pages[i]),
          selectedColor: Brand.sidebarTint,
          items: [
            SidebarItem(leading: icon(CupertinoIcons.square_stack_3d_down_right, 0), label: const Text('Library')),
            SidebarItem(leading: icon(CupertinoIcons.gear, 1), label: const Text('Settings')),
          ],
        ),
        bottom: const EngineStatusLine(),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        NeedsChoiceBanners(location: location),
        Expanded(child: child),
      ]),
    );
  }
}

/// The mark and "Kodama" at the top of the sidebar: quiet, not a banner.
class SidebarHeader extends StatelessWidget {
  const SidebarHeader({super.key});

  @override
  Widget build(BuildContext context) {
    final t = MacosTheme.of(context).typography;
    return Padding(
      key: const Key('sidebar-header'),
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
      child: Row(children: [
        const KodamaMark(size: 22),
        const SizedBox(width: 8),
        Text(Brand.name, style: t.headline.copyWith(fontWeight: FontWeight.w600)),
      ]),
    );
  }
}

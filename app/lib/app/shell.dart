import 'package:flutter/cupertino.dart';
import 'package:go_router/go_router.dart';
import 'package:macos_ui/macos_ui.dart';

import '../features/shell/engine_banner.dart';

/// The window: a sidebar (Library, Voices, Settings, engine status) and the current page.
class AppShell extends StatelessWidget {
  const AppShell({super.key, required this.location, required this.child});

  final String location;
  final Widget child;

  static const pages = ['/library', '/voices', '/settings'];

  @override
  Widget build(BuildContext context) {
    final index = pages.indexWhere(location.startsWith).clamp(0, pages.length - 1);
    return MacosWindow(
      sidebar: Sidebar(
        minWidth: 200,
        builder: (context, scroll) => SidebarItems(
          scrollController: scroll,
          currentIndex: index,
          onChanged: (i) => context.go(pages[i]),
          items: const [
            SidebarItem(leading: MacosIcon(CupertinoIcons.square_stack_3d_down_right), label: Text('Library')),
            SidebarItem(leading: MacosIcon(CupertinoIcons.person_2), label: Text('Voices')),
            SidebarItem(leading: MacosIcon(CupertinoIcons.gear), label: Text('Settings')),
          ],
        ),
        bottom: const EngineStatusLine(),
      ),
      child: child,
    );
  }
}

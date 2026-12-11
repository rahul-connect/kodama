import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// Closing the window never quits (it only hides; Kodama goes on in the menu bar). Quit is Cmd-Q / a Quit menu item.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationWillTerminate(_ notification: Notification) {
    Background.quitting = true
    super.applicationWillTerminate(notification)
  }

  /// M8c: clicking Kodama in the Dock / Finder while its window is hidden (dubbing in the background) shows it.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { Background.show() }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  /// "About Kodama" in the app menu opens the in-app About page (lib/features/about/).
  @IBAction func showAbout(_ sender: Any?) {
    guard let vc = mainFlutterWindow?.contentViewController as? FlutterViewController else { return }
    NSApp.activate(ignoringOtherApps: true)
    FlutterMethodChannel(name: "kodama/menu", binaryMessenger: vc.engine.binaryMessenger).invokeMethod("about", arguments: nil)
  }
}

import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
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

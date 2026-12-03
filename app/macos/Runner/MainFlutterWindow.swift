import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    // Same limits as lib/app/window.dart (AppWindow.minSize / startSize).
    self.contentMinSize = NSSize(width: 1000, height: 680)
    var frame = self.frame
    if frame.size.width < 1280 || frame.size.height < 820 {
      frame.size = NSSize(width: 1280, height: 820)
    }
    self.setFrame(frame, display: true)
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}

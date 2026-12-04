import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    PrefsMigration.run()  // before any plugin reads the settings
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
/// M7a rename (AI Dub Studio → Kodama): the bundle id changed, so macOS keeps the old settings under the old id.
/// Copy them over once, before Flutter reads them. The output folder is left at the new default (~/Movies/Kodama)
/// when it was the old default; files already in ~/Movies/AI Dub Studio stay where they are.
enum PrefsMigration {
  // Newest first: the M7a build used a placeholder id before the GitHub user name was set.
  static let oldDomains = ["io.github.your-username.kodama", "com.aidubstudio.aidubStudio"]
  static let doneKey = "flutter.migrated_from_ai_dub_studio"

  static func run() {
    let d = UserDefaults.standard
    if d.object(forKey: doneKey) != nil { return }
    let oldOutput = NSHomeDirectory() + "/Movies/AI Dub Studio"
    for name in oldDomains {
      guard let old = d.persistentDomain(forName: name), !old.isEmpty else { continue }
      for (k, v) in old where k.hasPrefix("flutter.") && k != doneKey && d.object(forKey: k) == nil {
        if k == "flutter.output_dir", (v as? String) == oldOutput { continue }
        d.set(v, forKey: k)
      }
      break
    }
    d.set(true, forKey: doneKey)
  }
}

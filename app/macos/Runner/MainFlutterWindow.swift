import Cocoa
import FlutterMacOS
import UserNotifications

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
    Notify.register(flutterViewController.engine.binaryMessenger)
    Bookmarks.register(flutterViewController.engine.binaryMessenger)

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

/// M7d: local notifications ("continues now", "dub finished") through UserNotifications, no plugin.
/// Channel "kodama/notify": status → "granted" | "denied" | "not_asked"; request → Bool (macOS asks once; the app
/// shows its own explainer first, docs/PERMISSIONS.md); show {title, body}. A refusal only turns notifications off.
enum Notify {
  static var channel: FlutterMethodChannel?

  static func register(_ messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "kodama/notify", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let center = UNUserNotificationCenter.current()
      switch call.method {
      case "status":
        center.getNotificationSettings { s in
          let v: String
          switch s.authorizationStatus {
          case .authorized, .provisional: v = "granted"
          case .denied: v = "denied"
          default: v = "not_asked"
          }
          DispatchQueue.main.async { result(v) }
        }
      case "request":
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in DispatchQueue.main.async { result(ok) } }
      case "show":
        let a = call.arguments as? [String: Any] ?? [:]
        let c = UNMutableNotificationContent()
        c.title = a["title"] as? String ?? "Kodama"
        c.body = a["body"] as? String ?? ""
        c.sound = .default
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)) { _ in
          DispatchQueue.main.async { result(nil) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }
}

/// M8b: follow moved dubs. Channel "kodama/bookmarks": remember {id, path} keeps a bookmark of the dubbed video
/// (in this app's UserDefaults, "kodama.bookmark.<id>"); resolve {id} → the file's path now (also when it was
/// moved or renamed, or is in the Trash) or nil; forget {id}. No security scope: the app is not sandboxed.
enum Bookmarks {
  static func key(_ id: String) -> String { "kodama.bookmark.\(id)" }

  static func register(_ messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "kodama/bookmarks", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let a = call.arguments as? [String: Any] ?? [:]
      guard let id = a["id"] as? String else { result(nil); return }
      let d = UserDefaults.standard
      switch call.method {
      case "remember":
        guard let path = a["path"] as? String,
              let data = try? URL(fileURLWithPath: path).bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        else { result(false); return }
        d.set(data, forKey: key(id))
        result(true)
      case "resolve":
        guard let data = d.data(forKey: key(id)) else { result(nil); return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: url.path)
        else { result(nil); return }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
          d.set(fresh, forKey: key(id))
        }
        result(url.path)
      case "forget":
        d.removeObject(forKey: key(id))
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

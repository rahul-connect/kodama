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
    Background.register(flutterViewController.engine.binaryMessenger, window: self)

    super.awakeFromNib()
  }

  /// The red close button / Cmd-W only closes (hides) the window, never with a question: jobs go on, the menu-bar
  /// item shows them, the menu-bar item or the Dock icon brings the window back. Only Cmd-Q / Quit ask.
  override func performClose(_ sender: Any?) {
    Background.hide()
  }

  override func close() {  // anything else that closes the window (e.g. the close button's own path): hide too
    if Background.quitting { super.close() } else { Background.hide() }
  }
}

/// M8c: Kodama keeps working without its window. Channel "kodama/background": keepOnClose(Bool); tray {visible,
/// title, lines, canPause} (a menu-bar item: the progress title, one greyed line per job, Open Kodama, Pause all,
/// Quit Kodama); show; hide. Menu choices go back to Dart as action("open" | "pauseAll" | "quit"). While the window
/// is hidden Kodama has no Dock icon (accessory) and the menu-bar item stays, also after the last dub finished.
enum Background {
  static var channel: FlutterMethodChannel?
  static weak var window: NSWindow?
  static var keepOnClose = false  // kept for older Dart code; closing always hides now
  static var quitting = false
  static var item: NSStatusItem?
  static var visible = false
  static var title = ""
  static var lines: [String] = []
  static var canPause = false
  static let target = MenuTarget()

  static func register(_ messenger: FlutterBinaryMessenger, window: NSWindow) {
    self.window = window
    let ch = FlutterMethodChannel(name: "kodama/background", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      switch call.method {
      case "keepOnClose":
        keepOnClose = call.arguments as? Bool ?? false
        result(nil)
      case "tray":
        let a = call.arguments as? [String: Any] ?? [:]
        visible = a["visible"] as? Bool ?? false
        title = a["title"] as? String ?? ""
        lines = a["lines"] as? [String] ?? []
        canPause = a["canPause"] as? Bool ?? false
        refresh()
        result(nil)
      case "appearance":  // Settings → Appearance: system (nil = follow macOS) | light | dark
        let a = call.arguments as? String ?? "system"
        NSApp.appearance = a == "dark" ? NSAppearance(named: .darkAqua) : a == "light" ? NSAppearance(named: .aqua) : nil
        current?.appearance = NSApp.appearance
        result(nil)
      case "darkSurfaces":  // the app is dark now: the sidebar is Kodama's navy, not the system's grey vibrancy
        darkSurfaces(call.arguments as? Bool ?? false)
        result(nil)
      case "show":
        show()
        result(nil)
      case "hide":
        hide()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }

  static var hidden: Bool { !(window?.isVisible ?? true) }

  /// Dark: the sidebar's native vibrancy views are hidden and the window background (seen through the sidebar, which
  /// macos_ui clears) is the dark sidebar token #0E1320. Light: the system sidebar, as before.
  static func darkSurfaces(_ dark: Bool) {
    guard let w = window else { return }
    w.backgroundColor = dark ? NSColor(srgbRed: 0x0E / 255.0, green: 0x13 / 255.0, blue: 0x20 / 255.0, alpha: 1)
                             : NSColor.windowBackgroundColor
    func walk(_ v: NSView) {
      if let e = v as? NSVisualEffectView { e.isHidden = dark }
      v.subviews.forEach(walk)
    }
    if let root = w.contentView?.superview ?? w.contentView { walk(root) }
  }

  static func show() {
    NSApp.setActivationPolicy(.regular)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    refresh()
  }

  static func hide() {
    window?.orderOut(nil)
    NSApp.setActivationPolicy(.accessory)
    refresh()
  }

  static func send(_ action: String) {
    channel?.invokeMethod("action", arguments: action)
  }

  static func refresh() {
    let show = visible || hidden
    if !show {
      if let it = item { NSStatusBar.system.removeStatusItem(it) }
      item = nil
      return
    }
    if item == nil {
      item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      if let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Kodama") {
        img.isTemplate = true
        item?.button?.image = img
        item?.button?.imagePosition = .imageLeading
      }
      item?.button?.toolTip = "Kodama"
      item?.button?.target = target
      item?.button?.action = #selector(MenuTarget.clicked)
      item?.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    item?.button?.title = title.isEmpty ? "" : " " + title
    let menu = NSMenu()
    menu.autoenablesItems = false
    for l in (lines.isEmpty ? ["Nothing is dubbing"] : lines) {
      let m = NSMenuItem(title: l, action: nil, keyEquivalent: "")
      m.isEnabled = false
      menu.addItem(m)
    }
    menu.addItem(.separator())
    menu.addItem(entry("Open Kodama", #selector(MenuTarget.open), enabled: true))
    menu.addItem(entry("Pause all", #selector(MenuTarget.pauseAll), enabled: canPause))
    menu.addItem(.separator())
    menu.addItem(entry("Quit Kodama", #selector(MenuTarget.quit), enabled: true))
    menu.appearance = NSApp.appearance  // the app's Appearance choice (nil: the menu bar's own)
    current = menu  // shown by a click (MenuTarget.clicked); the item has no fixed menu so a click can open the window
  }

  static var current: NSMenu?

  /// A click on the menu-bar icon: window hidden → the window comes back; window shown or a right / control click →
  /// the menu (one line per job, Open Kodama, Pause all, Quit Kodama).
  static func clicked() {
    let ev = NSApp.currentEvent
    let wantsMenu = ev?.type == .rightMouseUp || ev?.modifierFlags.contains(.control) == true
    if hidden && !wantsMenu {
      show()
      send("open")
      return
    }
    guard let it = item, let m = current else { return }
    it.menu = m
    it.button?.performClick(nil)
    it.menu = nil
  }

  static func entry(_ title: String, _ sel: Selector, enabled: Bool) -> NSMenuItem {
    let m = NSMenuItem(title: title, action: sel, keyEquivalent: "")
    m.target = target
    m.isEnabled = enabled
    return m
  }
}

final class MenuTarget: NSObject {
  @objc func clicked() { Background.clicked() }

  @objc func open() {
    Background.show()
    Background.send("open")
  }

  @objc func pauseAll() { Background.send("pauseAll") }

  @objc func quit() { Background.send("quit") }
}
/// M7a rename (AI Dub Studio → Kodama): the bundle id changed, so macOS keeps the old settings under the old id.
/// Copy them over once, before Flutter reads them. The output folder is left at the new default (~/Movies/Kodama)
/// when it was the old default; files already in ~/Movies/AI Dub Studio stay where they are.
enum PrefsMigration {
  // Newest first: the M7a build used a placeholder id before the GitHub user name was set.
  static let oldDomains = ["io.github.your-username.kodama", "com.aidubstudio.aidubStudio"]
  static let doneKey = "flutter.migrated_from_ai_dub_studio"

  static func run() {
    if KodamaHome.dir != nil { return }  // $KODAMA_HOME: the settings live in its own file, nothing to copy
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
      case "bounce":  // asks for attention in the Dock; never brings the window to the front by itself
        NSApp.requestUserAttention(.informationalRequest)
        result(nil)
      case "show":
        let a = call.arguments as? [String: Any] ?? [:]
        let c = UNMutableNotificationContent()
        c.title = a["title"] as? String ?? "Kodama"
        c.body = a["body"] as? String ?? ""
        c.sound = .default
        if let act = a["action"] as? String { c.userInfo = ["action": act] }
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)) { _ in
          DispatchQueue.main.async { result(nil) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
    UNUserNotificationCenter.current().delegate = NotifyDelegate.shared
  }
}

/// A click on a notification: the window comes back (the user asked for it) and the app gets the action
/// ("choice:<job>" opens the best-model choice).
final class NotifyDelegate: NSObject, UNUserNotificationCenterDelegate {
  static let shared = NotifyDelegate()

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                              withCompletionHandler done: @escaping () -> Void) {
    let act = response.notification.request.content.userInfo["action"] as? String
    DispatchQueue.main.async {
      Background.show()
      if let act = act { Notify.channel?.invokeMethod("clicked", arguments: act) }
      done()
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                              withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
    done([.banner, .sound])  // shown even while Kodama is open behind other windows
  }
}

/// `$KODAMA_HOME` isolates everything: the app's own native values (bookmarks) go to `<KODAMA_HOME>/native.plist`
/// instead of this app's UserDefaults.
enum KodamaHome {
  static let dir: String? = {
    let h = ProcessInfo.processInfo.environment["KODAMA_HOME"] ?? ""
    return h.isEmpty ? nil : h
  }()
  static var file: String { (dir ?? "") + "/native.plist" }
  static func data(_ key: String) -> Data? {
    guard dir != nil else { return UserDefaults.standard.data(forKey: key) }
    return (NSDictionary(contentsOfFile: file) as? [String: Any])?[key] as? Data
  }
  static func set(_ value: Data?, _ key: String) {
    guard let dir = dir else {
      if let v = value { UserDefaults.standard.set(v, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
      return
    }
    var all = (NSDictionary(contentsOfFile: file) as? [String: Any]) ?? [:]
    all[key] = value
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    (all as NSDictionary).write(toFile: file, atomically: true)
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
      switch call.method {
      case "remember":
        guard let path = a["path"] as? String,
              let data = try? URL(fileURLWithPath: path).bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        else { result(false); return }
        KodamaHome.set(data, key(id))
        result(true)
      case "resolve":
        guard let data = KodamaHome.data(key(id)) else { result(nil); return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: url.path)
        else { result(nil); return }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
          KodamaHome.set(fresh, key(id))
        }
        result(url.path)
      case "forget":
        KodamaHome.set(nil, key(id))
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

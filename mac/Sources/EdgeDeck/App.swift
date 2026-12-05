import AppKit
import CoreLocation
import UserNotifications
import WebKit

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  let service = Service()
  let deck = DeckWindow()
  var statusItem: NSStatusItem!
  let location = CLLocationManager()
  var updateItem: NSMenuItem?

  func applicationDidFinishLaunching(_ notification: Notification) {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    statusItem.button?.image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "Edge Deck")
    let menu = NSMenu(); menu.delegate = self; statusItem.menu = menu
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    // Wi-Fi network names need Location Services on macOS.
    if location.authorizationStatus == .notDetermined { location.requestWhenInUseAuthorization() }
    deck.onHide = { [weak self] in self?.service.event(["event": "window", "fullScreen": false]) }
    service.onMessage = { [weak self] message in self?.handle(message) }
    service.start()
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
      self?.service.event(["event": "screens", "screens": Screens.list()])
      self?.deck.screensChanged()
    }
  }

  // Opening the app again (Finder, Spotlight, a second launch) brings the deck back.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    service.event(["event": "reopen"]); deck.show(); return false
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    service.stop(); return .terminateNow
  }

  // MARK: Menu bar

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    menu.addItem(item("Show Edge Deck", #selector(showFull)))
    menu.addItem(item("Show in a Window", #selector(showWindowed)))
    let displays = NSMenuItem(title: "Move to Display", action: nil, keyEquivalent: ""); let sub = NSMenu()
    for screen in NSScreen.screens {
      let entry = item(screen.localizedName, #selector(moveTo(_:))); entry.representedObject = Screens.id(screen)
      entry.state = deck.window?.screen == screen ? .on : .off; sub.addItem(entry)
    }
    displays.submenu = sub; menu.addItem(displays)
    menu.addItem(.separator())
    if let updateItem { menu.addItem(updateItem); menu.addItem(.separator()) }
    let login = item("Open at Login", #selector(toggleLogin)); login.state = LoginItem.status() == "enabled" ? .on : .off; menu.addItem(login)
    menu.addItem(item("Open Service Log", #selector(openLog)))
    menu.addItem(.separator())
    menu.addItem(item("Quit Edge Deck", #selector(quit), key: "q"))
  }
  func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
    let entry = NSMenuItem(title: title, action: action, keyEquivalent: key); entry.target = self; return entry
  }
  @objc func showFull() { service.event(["event": "action", "word": "show"]) }
  @objc func showWindowed() { service.event(["event": "action", "word": "windowed"]) }
  @objc func moveTo(_ sender: NSMenuItem) { if let id = sender.representedObject as? UInt32 { deck.move(to: id) } }
  @objc func toggleLogin() { _ = LoginItem.set(LoginItem.status() != "enabled") }
  @objc func openLog() { NSWorkspace.shared.open(Service.logFile) }
  @objc func quit() {
    // The service tidies up first, then asks to quit; quit anyway if it does not.
    service.event(["event": "action", "word": "quit"])
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.terminate(nil) }
  }

  // MARK: Service requests

  func handle(_ message: [String: Any]) {
    let op = message["op"] as? String ?? ""
    let id = message["id"]
    func reply(_ data: Any?) { if let id { service.reply(id, data: data) } }
    func fail(_ error: String) { if let id { service.reply(id, error: error) } }
    switch op {
    case "keychain-key":
      // Off the main thread: macOS may ask the user before it hands over the key.
      DispatchQueue.global().async {
        let key = Keychain.credentialKey()
        DispatchQueue.main.async { if let key { reply(key) } else { fail("macOS Keychain did not provide the credential key.") } }
      }
    case "screens": reply(Screens.list())
    case "window-open":
      deck.open(url: message["url"] as? String ?? "", display: (message["display"] as? NSNumber)?.uint32Value, fullScreen: message["fullScreen"] as? Bool ?? true)
      reply(["fullScreen": deck.fullScreen])
    case "window-fullscreen":
      deck.setFullScreen(message["enabled"] as? Bool ?? true); deck.show(); reply(["fullScreen": deck.fullScreen])
    case "window-activate": deck.show(); reply(true)
    case "window-move":
      if let display = (message["display"] as? NSNumber)?.uint32Value, deck.move(to: display) { reply(true) } else { fail("Display is no longer connected.") }
    case "window-inspect": reply(deck.inspect())
    case "window-close": deck.window?.orderOut(nil)
    case "tray": tray(message["line"] as? String ?? "")
    case "file-icon": reply(Icons.png(forFile: message["path"] as? String ?? "", size: 128))
    case "choose-app": reply(Icons.chooseApp(title: message["title"] as? String ?? ""))
    case "login-item":
      if let enabled = message["enabled"] as? Bool {
        if let error = LoginItem.set(enabled) { fail(error) } else { reply(LoginItem.status()) }
      } else { reply(LoginItem.status()) }
    case "quit": NSApp.terminate(nil)
    default: fail("Unknown request.")
    }
  }

  // The lines lib/tray.cjs documents: update offers and notifications.
  func tray(_ line: String) {
    let (word, rest) = line.split(separator: " ", maxSplits: 1).map(String.init).splitFirst()
    switch word {
    case "update": updateItem = NSMenuItem(title: "Update to \(rest) on GitHub", action: #selector(openReleases), keyEquivalent: ""); updateItem?.target = self
    case "current": updateItem = nil
    case "notice": Notifications.show(title: "Edge Deck", body: rest)
    case "failed": Notifications.show(title: "Edge Deck", body: rest)
    case "toast":
      guard let data = Data(base64Encoded: rest), let toast = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
      Notifications.show(title: toast["title"] as? String ?? "Edge Deck", body: toast["body"] as? String ?? "", subtitle: toast["attribution"] as? String, image: toast["image"] as? String ?? toast["logo"] as? String)
    default: break
    }
  }
  @objc func openReleases() { NSWorkspace.shared.open(URL(string: "https://github.com/sb3ku/edge-deck/releases/latest")!) }
}

extension Array where Element == String {
  func splitFirst() -> (String, String) { (first ?? "", count > 1 ? self[1] : "") }
}

// MARK: - Node.js service

// Runs main.cjs on Node.js and carries the JSON-line channel lib/mac-host.cjs describes.
final class Service {
  var onMessage: (([String: Any]) -> Void)?
  private var process: Process?
  private var input: FileHandle?
  private var buffer = Data()
  private var stopping = false
  private var restarts = 0
  static let logFile: URL = {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Edge Deck", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent("service.log")
  }()

  // The service's files: EDGE_DECK_ROOT for development, else the copy inside the app.
  static var root: URL {
    if let root = ProcessInfo.processInfo.environment["EDGE_DECK_ROOT"] { return URL(fileURLWithPath: root) }
    return Bundle.main.resourceURL!.appendingPathComponent("app")
  }

  static func findNode() -> String? {
    let environment = ProcessInfo.processInfo.environment
    var candidates = [environment["EDGE_DECK_NODE"], "/opt/homebrew/bin/node", "/usr/local/bin/node"].compactMap { $0 }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    candidates.append("\(home)/.volta/bin/node")
    // nvm: the newest installed version.
    if let versions = try? FileManager.default.contentsOfDirectory(atPath: "\(home)/.nvm/versions/node") {
      candidates += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { "\(home)/.nvm/versions/node/\($0)/bin/node" }
    }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
  }

  func start() {
    guard let node = Service.findNode() else {
      let alert = NSAlert()
      alert.messageText = "Edge Deck needs Node.js"
      alert.informativeText = "Install Node.js 20 or later (for example with Homebrew: brew install node), then open Edge Deck again."
      alert.addButton(withTitle: "Open nodejs.org"); alert.addButton(withTitle: "Quit")
      NSApp.activate(ignoringOtherApps: true)
      if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "https://nodejs.org")!) }
      NSApp.terminate(nil); return
    }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: node)
    child.arguments = [Service.root.appendingPathComponent("main.cjs").path]
    child.currentDirectoryURL = Service.root
    var environment = ProcessInfo.processInfo.environment
    environment["EDGE_DECK_HELPER"] = Bundle.main.executablePath
    // Apps start with a short PATH; FFmpeg (printer cameras) usually lives in Homebrew.
    environment["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
    child.environment = environment
    let toService = Pipe(), fromService = Pipe()
    child.standardInput = toService; child.standardOutput = fromService
    if !FileManager.default.fileExists(atPath: Service.logFile.path) { FileManager.default.createFile(atPath: Service.logFile.path, contents: nil) }
    if let log = try? FileHandle(forWritingTo: Service.logFile) { log.seekToEndOfFile(); child.standardError = log }
    fromService.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let chunk = handle.availableData
      DispatchQueue.main.async { self?.receive(chunk) }
    }
    child.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.ended() } }
    do { try child.run() } catch { NSLog("Edge Deck service did not start: \(error)"); NSApp.terminate(nil); return }
    process = child; input = toService.fileHandleForWriting; buffer = Data()
  }

  private func receive(_ chunk: Data) {
    buffer.append(chunk)
    while let end = buffer.firstIndex(of: 0x0A) {
      let line = buffer.subdata(in: buffer.startIndex..<end); buffer.removeSubrange(buffer.startIndex...end)
      if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { onMessage?(message) }
    }
    if buffer.count > 16_000_000 { buffer = Data() }
  }

  // If the service stops on its own, start it again (a few times).
  private func ended() {
    process = nil; input = nil
    if stopping { return }
    if restarts < 3 { restarts += 1; DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.start() } }
    else { NSApp.terminate(nil) }
  }

  func stop() { stopping = true; try? input?.close(); process?.terminate() }

  private func write(_ object: [String: Any]) {
    guard let input, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    try? input.write(contentsOf: data + Data([0x0A]))
  }
  func event(_ object: [String: Any]) { write(object) }
  func reply(_ id: Any, data: Any?) { write(["id": id, "ok": true, "data": data ?? NSNull()]) }
  func reply(_ id: Any, error: String) { write(["id": id, "ok": false, "error": error]) }
}

// MARK: - Dashboard window

// A panel that does not activate the app when touched, so typing elsewhere keeps its focus.
final class DeckPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  var onEscape: (() -> Void)?
  override func cancelOperation(_ sender: Any?) { onEscape?() }
}
final class DeckWebView: WKWebView {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class DeckWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
  var window: DeckPanel?
  var web: DeckWebView?
  var fullScreen = true
  var displayId: UInt32?
  var onHide: (() -> Void)?
  private var url: URL?

  func open(url text: String, display: UInt32?, fullScreen: Bool) {
    guard let url = URL(string: text), url.host == "127.0.0.1" else { return }
    self.url = url; displayId = display ?? Screens.edgeScreen().map(Screens.id)
    if window == nil { build() }
    web?.load(URLRequest(url: url))
    setFullScreen(fullScreen); show()
  }

  private func build() {
    let configuration = WKWebViewConfiguration()
    configuration.mediaTypesRequiringUserActionForPlayback = []
    configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
    let web = DeckWebView(frame: .zero, configuration: configuration)
    if #available(macOS 13.3, *) { web.isInspectable = true }
    web.setValue(false, forKey: "drawsBackground")
    web.navigationDelegate = self; web.uiDelegate = self
    let panel = DeckPanel(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 360), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.backgroundColor = .black
    panel.title = "Edge Deck"
    panel.contentView = web
    panel.delegate = self
    panel.onEscape = { [weak self] in if self?.fullScreen == true { self?.setFullScreen(false); self?.onHide?() } }
    window = panel; self.web = web
  }

  var screen: NSScreen? {
    NSScreen.screens.first { Screens.id($0) == displayId } ?? Screens.edgeScreen() ?? NSScreen.main
  }

  // Full screen: a borderless panel over the whole display, above its menu bar,
  // on every Space. Windowed: an ordinary titled window on that display.
  func setFullScreen(_ enabled: Bool) {
    guard let window, let screen else { return }
    fullScreen = enabled
    if enabled {
      window.styleMask = [.borderless, .nonactivatingPanel]
      window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
      window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
      window.setFrame(screen.frame, display: true)
    } else {
      window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .nonactivatingPanel]
      window.level = .normal
      window.collectionBehavior = [.managed, .fullScreenNone]
      let area = screen.visibleFrame
      let size = NSSize(width: min(area.width, max(960, area.width * 0.8)), height: min(area.height, max(300, area.height * 0.8)))
      window.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height), display: true)
    }
  }

  func show() { window?.orderFrontRegardless(); window?.makeKey() }

  @discardableResult func move(to id: UInt32) -> Bool {
    guard NSScreen.screens.contains(where: { Screens.id($0) == id }) else { return false }
    displayId = id; setFullScreen(fullScreen); return true
  }

  // A display came or went: put the deck back on its display (or the EDGE).
  func screensChanged() {
    if !NSScreen.screens.contains(where: { Screens.id($0) == displayId }) { displayId = Screens.edgeScreen().map(Screens.id) }
    if window?.isVisible == true { setFullScreen(fullScreen) }
  }

  func inspect() -> [String: Any] {
    let frame = window?.frame ?? .zero
    return ["ready": window != nil, "left": frame.minX, "top": frame.minY, "width": frame.width, "height": frame.height, "fullScreen": fullScreen, "display": displayId ?? 0]
  }

  // Closing the window hides it; the menu bar icon brings it back.
  func windowShouldClose(_ sender: NSWindow) -> Bool { sender.orderOut(nil); onHide?(); return false }

  // Links that leave the dashboard open in the default browser or app.
  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    guard let target = action.request.url else { decisionHandler(.cancel); return }
    if action.targetFrame?.isMainFrame != false, target.host != "127.0.0.1", !["about", "blob", "data"].contains(target.scheme ?? "") {
      NSWorkspace.shared.open(target); decisionHandler(.cancel); return
    }
    decisionHandler(.allow)
  }
  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if let target = action.request.url { NSWorkspace.shared.open(target) }
    return nil
  }
  // Debugging: EDGE_DECK_SNAPSHOT=<file.png> saves what the deck shows a few seconds after loading.
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let file = ProcessInfo.processInfo.environment["EDGE_DECK_SNAPSHOT"] else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
      webView.takeSnapshot(with: nil) { image, _ in
        guard let tiff = image?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: file))
      }
    }
  }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if let url { webView.load(URLRequest(url: url)) } }
}

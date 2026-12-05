import AppKit
import Security
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications

// The 32-byte key that encrypts saved credentials (lib/mac-host.cjs), kept in
// the login Keychain. Created on first use.
enum Keychain {
  static let service = "Edge Deck Safe Storage"
  static func credentialKey() -> String? {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "Edge Deck", kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var found: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &found)
    if status == errSecSuccess, let data = found as? Data, data.count == 32 { return data.base64EncodedString() }
    guard status == errSecItemNotFound else { return nil }
    var key = Data(count: 32)
    guard key.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else { return nil }
    let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "Edge Deck", kSecAttrLabel as String: service, kSecValueData as String: key]
    return SecItemAdd(item as CFDictionary, nil) == errSecSuccess ? key.base64EncodedString() : nil
  }
}

// Displays shaped like lib/runtime.cjs's: points, top-left origin.
enum Screens {
  static func id(_ screen: NSScreen) -> UInt32 { (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0 }
  // The XENEON EDGE by name, or a display of its shape (2560 x 720).
  static func edgeScreen() -> NSScreen? {
    NSScreen.screens.first { $0.localizedName.range(of: "xeneon", options: .caseInsensitive) != nil }
      ?? NSScreen.screens.first { abs($0.frame.width / $0.frame.height - 2560.0 / 720.0) < 0.08 }
  }
  static func list() -> [[String: Any]] {
    let top = NSScreen.screens.first?.frame.maxY ?? 0
    func rect(_ frame: NSRect) -> [String: Int] { ["x": Int(frame.minX), "y": Int(top - frame.maxY), "width": Int(frame.width), "height": Int(frame.height)] }
    return NSScreen.screens.enumerated().map { index, screen in
      let bounds = rect(screen.frame)
      return ["id": id(screen), "label": screen.localizedName, "scaleFactor": screen.backingScaleFactor, "primary": index == 0,
              "bounds": bounds, "nativeBounds": bounds, "workArea": rect(screen.visibleFrame), "size": ["width": bounds["width"]!, "height": bounds["height"]!]]
    }
  }
}

enum Icons {
  static func png(_ image: NSImage, size: CGFloat) -> String? {
    let target = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in image.draw(in: rect); return true }
    guard let tiff = target.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
    return bitmap.representation(using: .png, properties: [:])?.base64EncodedString()
  }
  static func png(forFile path: String, size: CGFloat) -> String? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    return png(NSWorkspace.shared.icon(forFile: path), size: size)
  }
  // An app for the dock: Applications is where most are.
  static func chooseApp(title: String) -> String? {
    let panel = NSOpenPanel()
    panel.title = title.isEmpty ? "Choose an app" : title.replacingOccurrences(of: " or shortcut", with: "")
    panel.allowedContentTypes = [.application]
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
    NSApp.activate(ignoringOtherApps: true)
    return panel.runModal() == .OK ? panel.url?.path : nil
  }
}

// Open at login (System Settings → General → Login Items).
enum LoginItem {
  static func status() -> String {
    switch SMAppService.mainApp.status {
    case .enabled: return "enabled"
    case .requiresApproval: return "requiresApproval"
    case .notFound: return "unavailable"
    default: return "disabled"
    }
  }
  static func set(_ enabled: Bool) -> String? {
    do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; return nil }
    catch { return "macOS did not change the login item: \(error.localizedDescription)" }
  }
}

enum Notifications {
  static func show(title: String, body: String, subtitle: String? = nil, image: String? = nil) {
    let content = UNMutableNotificationContent()
    content.title = title; content.body = body; if let subtitle { content.subtitle = subtitle }
    // macOS moves an attachment's file into its own store: hand it a copy.
    if let image, FileManager.default.fileExists(atPath: image) {
      let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\((image as NSString).pathExtension)")
      if (try? FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)) != nil,
         let attachment = try? UNNotificationAttachment(identifier: "image", url: copy) { content.attachments = [attachment] }
    }
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
  }
}

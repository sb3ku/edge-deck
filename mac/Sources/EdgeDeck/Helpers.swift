import AppKit
import AudioToolbox
import CoreAudio
import CoreWLAN
import IOBluetooth
import IOKit
import IOKit.ps

// Helpers the Node.js service spawns, each speaking the JSON lines of the
// Windows script it replaces (scripts/media.ps1, system-controls.ps1,
// pc-stats.ps1, screen-time.ps1). Requests arrive on stdin; work runs on the
// main thread; each helper ends with its service (stdin closed or parent gone).
enum Helpers {
  static func run(_ name: String, _ arguments: [String]) {
    let parent = arguments.first.flatMap { pid_t($0) } ?? getppid()
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in if kill(parent, 0) != 0 || getppid() == 1 { exit(0) } }
    switch name {
    case "media": readLines { line in MediaHelper.handle(line) }
    case "controls": readLines { line in ControlsHelper.handle(line) }
    case "stats":
      let interval = arguments.count > 1 ? (Double(arguments[1]) ?? 2000) / 1000 : 2
      StatsHelper.tick(); Timer.scheduledTimer(withTimeInterval: max(1, interval), repeats: true) { _ in StatsHelper.tick() }
    case "screen-time":
      ScreenTimeHelper.tick(); Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in ScreenTimeHelper.tick() }
    default: exit(2)
    }
    RunLoop.main.run()
  }

  static func readLines(_ handle: @escaping (String) -> Void) {
    Thread.detachNewThread {
      while let line = readLine() { DispatchQueue.main.sync { handle(line) } }
      exit(0)
    }
  }

  static func send(_ object: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) else { return }
    FileHandle.standardOutput.write((text + "\n").data(using: .utf8)!)
  }

  @discardableResult static func appleScript(_ source: String) throws -> NSAppleEventDescriptor {
    var error: NSDictionary?
    guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error), error == nil else {
      let message = error?[NSAppleScript.errorMessage] as? String ?? "macOS did not run that."
      throw NSError(domain: "EdgeDeck", code: 1, userInfo: [NSLocalizedDescriptionKey: message.contains("Not authorized") ? "Allow Edge Deck under System Settings → Privacy & Security → Automation." : message])
    }
    return result
  }

  static func exec(_ path: String, _ arguments: [String]) -> String {
    let process = Process(); process.executableURL = URL(fileURLWithPath: path); process.arguments = arguments
    let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
  }

  // The frontmost app's top window (layer 0), front to back; no Screen Recording needed for bounds.
  static func frontWindow() -> (pid: pid_t, bounds: CGRect)? {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    for window in windows where (window[kCGWindowLayer as String] as? Int) == 0 {
      guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, let raw = window[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary), bounds.width > 50, bounds.height > 50 else { continue }
      return (pid, bounds)
    }
    return nil
  }
  static var screenLocked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true }
  // A game or other app covering a whole display.
  static var fullScreenAppInFront: Bool {
    guard let front = frontWindow(), NSRunningApplication(processIdentifier: front.pid)?.bundleIdentifier != Bundle.main.bundleIdentifier else { return false }
    var count: UInt32 = 0; var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    CGGetActiveDisplayList(16, &displays, &count)
    return displays.prefix(Int(count)).contains { CGDisplayBounds($0).equalTo(front.bounds) }
  }
}

// MARK: - Audio (Core Audio)

enum Audio {
  static let system = AudioObjectID(kAudioObjectSystemObject)
  static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }
  static func devices() -> [AudioObjectID] {
    var where_ = address(kAudioHardwarePropertyDevices); var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &where_, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    return AudioObjectGetPropertyData(system, &where_, 0, nil, &size, &ids) == noErr ? ids : []
  }
  static func defaultDevice(input: Bool) -> AudioObjectID {
    var where_ = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
    var id = AudioObjectID(0); var size = UInt32(MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(system, &where_, 0, nil, &size, &id); return id
  }
  static func setDefault(_ id: AudioObjectID, input: Bool) -> Bool {
    var where_ = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice); var value = id
    return AudioObjectSetPropertyData(system, &where_, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value) == noErr
  }
  static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var where_ = address(selector); var value: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &where_, 0, nil, &size, &value) == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
  }
  static func has(_ id: AudioObjectID, input: Bool) -> Bool {
    var where_ = address(kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput); var size: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &where_, 0, nil, &size) == noErr && size > 0
  }
  static func list(input: Bool) -> [[String: Any]] {
    let current = defaultDevice(input: input)
    return devices().filter { has($0, input: input) }.compactMap { id in
      guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
      return ["id": uid, "name": string(id, kAudioObjectPropertyName) ?? "Audio device", "isDefault": id == current]
    }
  }
  static func device(uid: String, input: Bool) -> AudioObjectID? { devices().first { has($0, input: input) && string($0, kAudioDevicePropertyDeviceUID) == uid } }
  static func volume() -> Float32? {
    var where_ = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    let id = defaultDevice(input: false); guard AudioObjectHasProperty(id, &where_) else { return nil }
    var value = Float32(0); var size = UInt32(MemoryLayout<Float32>.size)
    return AudioObjectGetPropertyData(id, &where_, 0, nil, &size, &value) == noErr ? value : nil
  }
  static func setVolume(_ level: Float32) -> Bool {
    var where_ = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput); var value = level
    return AudioObjectSetPropertyData(defaultDevice(input: false), &where_, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
  }
  static func muted(input: Bool) -> Bool? {
    var where_ = address(kAudioDevicePropertyMute, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
    let id = defaultDevice(input: input); guard AudioObjectHasProperty(id, &where_) else { return nil }
    var value = UInt32(0); var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &where_, 0, nil, &size, &value) == noErr ? value != 0 : nil
  }
  static func setMuted(_ muted: Bool, input: Bool) -> Bool {
    var where_ = address(kAudioDevicePropertyMute, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput); var value = UInt32(muted ? 1 : 0)
    return AudioObjectSetPropertyData(defaultDevice(input: input), &where_, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
  }
}

// MARK: - Media (scripts/media.ps1)

// What plays in Spotify or Music (AppleScript, only while the app is open: asking
// a closed app would launch it), the output volume, audio devices and presence.
enum MediaHelper {
  static let players = [("com.spotify.client", "Spotify"), ("com.apple.Music", "Music")]
  static var artwork: (key: String, data: String?)?

  static func handle(_ line: String) {
    guard let data = line.data(using: .utf8), let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let id = request["id"] else { return }
    do {
      try command(request["action"] as? String ?? "state", request["value"])
      Helpers.send(["id": id, "ok": true, "state": state()])
    } catch { Helpers.send(["id": id, "ok": false, "error": error.localizedDescription]) }
  }

  static func runningPlayer() -> String? {
    players.first { player in NSRunningApplication.runningApplications(withBundleIdentifier: player.0).isEmpty == false }?.1
  }

  static func fail(_ message: String) -> NSError { NSError(domain: "EdgeDeck", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }

  static func command(_ action: String, _ value: Any?) throws {
    switch action {
    case "state": return
    case "play-pause", "next", "previous":
      guard let player = runningPlayer() else { throw fail("Open Spotify or Music to control playback.") }
      try Helpers.appleScript("tell application \"\(player)\" to \(["play-pause": "playpause", "next": "next track", "previous": "previous track"][action]!)")
    case "volume":
      guard let level = (value as? NSNumber)?.floatValue, Audio.setVolume(level / 100) else { throw fail("This output's volume cannot be changed here.") }
    case "spotify-volume":
      guard let level = (value as? NSNumber)?.intValue, runningPlayer() == "Spotify" else { throw fail("Spotify is not open on this Mac.") }
      try Helpers.appleScript("tell application \"Spotify\" to set sound volume to \(max(0, min(100, level)))")
    case "audio-output", "audio-input":
      let input = action == "audio-input"
      guard let uid = value as? String, let device = Audio.device(uid: uid, input: input) else { throw fail("That audio device is no longer available.") }
      guard Audio.setDefault(device, input: input) else { throw fail("macOS did not switch the audio device.") }
    case "mute-output", "mute-input":
      guard let muted = value as? Bool, Audio.setMuted(muted, input: action == "mute-input") else { throw fail("This device cannot be muted here.") }
    default: throw fail("Unsupported media action.")
    }
  }

  static func state() -> [String: Any] {
    var state: [String: Any] = ["connected": false, "title": "", "artist": "", "source": "", "playing": false, "volume": NSNull(),
      "canPlay": false, "canPause": false, "canNext": false, "canPrevious": false, "error": NSNull(), "volumeError": NSNull(),
      "artwork": NSNull(), "artworkKey": NSNull(), "spotifyVolume": NSNull(),
      "presence": Helpers.screenLocked ? "away" : Helpers.fullScreenAppInFront ? "fullscreen" : "normal",
      "audio": ["outputs": Audio.list(input: false), "inputs": Audio.list(input: true), "outputMuted": Audio.muted(input: false) as Any? ?? NSNull(), "inputMuted": Audio.muted(input: true) as Any? ?? NSNull(), "error": NSNull()]]
    if let volume = Audio.volume() { state["volume"] = Int((volume * 100).rounded()) } else { state["volumeError"] = "This output has no volume control." }
    guard let player = runningPlayer() else { artwork = nil; return state }
    let spotify = player == "Spotify"
    let script = """
    tell application "\(player)"
      set s to player state as string
      if s is "stopped" then return {s, "", "", "", \(spotify ? "sound volume" : "0")}
      return {s, name of current track, artist of current track, \(spotify ? "artwork url of current track" : "\"\""), \(spotify ? "sound volume" : "0")}
    end tell
    """
    guard let result = try? Helpers.appleScript(script), result.numberOfItems >= 5 else { state["error"] = "\(player) did not answer."; return state }
    let playerState = result.atIndex(1)?.stringValue ?? "stopped"
    let title = result.atIndex(2)?.stringValue ?? ""
    state.merge(["connected": !title.isEmpty, "title": title, "artist": result.atIndex(3)?.stringValue ?? "", "source": player, "playing": playerState == "playing",
                 "canPlay": true, "canPause": true, "canNext": true, "canPrevious": true]) { $1 }
    if spotify { state["spotifyVolume"] = Int(result.atIndex(5)?.int32Value ?? 0) }
    // The cover, fetched once per song.
    if let url = result.atIndex(4)?.stringValue, url.hasPrefix("https://") {
      if artwork?.key != url { artwork = (url, (try? Data(contentsOf: URL(string: url)!)).map { "data:image/jpeg;base64,\($0.base64EncodedString())" }) }
      state["artwork"] = artwork?.data ?? NSNull(); state["artworkKey"] = url
    }
    return state
  }
}

// MARK: - Quick controls (scripts/system-controls.ps1)

enum ControlsHelper {
  static var wifi: CWInterface? { CWWiFiClient.shared().interface() }

  static func handle(_ line: String) {
    let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
    guard parts.count == 2, let id = Int(parts[0]) else { return }
    let command = parts[1]
    do {
      switch command {
      case "state": break
      case "wifi-list": Helpers.send(["id": id, "ok": true, "data": wifiList()]); return
      case "bt-list": Helpers.send(["id": id, "ok": true, "data": bluetoothList()]); return
      case "batteries": Helpers.send(["id": id, "ok": true, "data": batteries()]); return
      case "wifi-disconnect": wifi?.disassociate(); Helpers.send(["id": id, "ok": true, "data": wifiList()]); return
      case "sleep":
        Helpers.send(["id": id, "ok": true, "state": state()]); _ = Helpers.exec("/usr/bin/pmset", ["sleepnow"]); return
      case "lock": lock()
      case "restart": try Helpers.appleScript("tell application \"System Events\" to restart")
      case "shutdown": try Helpers.appleScript("tell application \"System Events\" to shut down")
      case "radio WiFi On", "radio WiFi Off":
        guard let wifi else { throw MediaHelper.fail("This Mac has no Wi-Fi.") }
        try wifi.setPower(command.hasSuffix("On"))
      case "radio Bluetooth On", "radio Bluetooth Off":
        guard setBluetooth(command.hasSuffix("On")) else { throw MediaHelper.fail("macOS did not change Bluetooth.") }
        Thread.sleep(forTimeInterval: 1)
      case "dark On", "dark Off":
        try Helpers.appleScript("tell application \"System Events\" to tell appearance preferences to set dark mode to \(command.hasSuffix("On"))")
      default:
        if command.hasPrefix("wifi-connect "), let data = Data(base64Encoded: String(command.dropFirst(13))), let ssid = String(data: data, encoding: .utf8) {
          try connect(ssid); Helpers.send(["id": id, "ok": true, "data": wifiList()]); return
        }
        throw MediaHelper.fail("Unknown quick control.")
      }
      Helpers.send(["id": id, "ok": true, "state": state()])
    } catch { Helpers.send(["id": id, "ok": false, "error": error.localizedDescription]) }
  }

  static func state() -> [String: Any] {
    CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
    let dark = (CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String) == "Dark"
    let bluetooth = IOBluetoothHostController.default().map { $0.powerState == kBluetoothHCIPowerStateON }
    return ["wifi": wifi.map { $0.powerOn() } as Any? ?? NSNull(), "bluetooth": bluetooth as Any? ?? NSNull(), "dark": dark, "radiosAllowed": true]
  }

  // IOBluetooth's own switch (the one blueutil uses); not in the public headers.
  static func setBluetooth(_ on: Bool) -> Bool {
    guard let library = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY), let symbol = dlsym(library, "IOBluetoothPreferenceSetControllerPowerState") else { return false }
    typealias Set = @convention(c) (Int32) -> Void
    unsafeBitCast(symbol, to: Set.self)(on ? 1 : 0); return true
  }

  // Lock the screen now (login.framework), else sleep the display, which locks when a password is required.
  static func lock() {
    if let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY), let symbol = dlsym(library, "SACLockScreenImmediate") {
      typealias Lock = @convention(c) () -> Int32
      _ = unsafeBitCast(symbol, to: Lock.self)(); return
    }
    _ = Helpers.exec("/usr/bin/pmset", ["displaysleepnow"])
  }

  static func wifiList() -> [[String: Any]] {
    guard let wifi, wifi.powerOn() else { return [] }
    let current = wifi.ssid()
    let saved = Set((wifi.configuration()?.networkProfiles.array as? [CWNetworkProfile] ?? []).compactMap { $0.ssid })
    let networks = (try? wifi.scanForNetworks(withName: nil)) ?? []
    var best: [String: CWNetwork] = [:]
    for network in networks { if let ssid = network.ssid, (best[ssid]?.rssiValue ?? -1000) < network.rssiValue { best[ssid] = network } }
    return best.values.sorted { $0.rssiValue > $1.rssiValue }.prefix(20).map { network in
      ["ssid": network.ssid ?? "", "signal": max(0, min(100, (network.rssiValue + 100) * 2)), "secure": !network.supportsSecurity(.none), "connected": network.ssid == current, "saved": saved.contains(network.ssid ?? "") || network.ssid == current]
    }
  }

  static func connect(_ ssid: String) throws {
    guard let wifi else { throw MediaHelper.fail("This Mac has no Wi-Fi.") }
    guard let network = (try? wifi.scanForNetworks(withName: ssid))?.first else { throw MediaHelper.fail("That network is out of range.") }
    do { try wifi.associate(to: network, password: nil) }
    catch { throw MediaHelper.fail("Join this network once in Wi-Fi settings first.") }
  }

  static func bluetoothList() -> [[String: Any]] {
    (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).prefix(20).map { device in
      let kind = device.deviceClassMajor == kBluetoothDeviceClassMajorAudio ? "audio" : device.deviceClassMajor == kBluetoothDeviceClassMajorPeripheral ? "input" : device.deviceClassMajor == kBluetoothDeviceClassMajorPhone ? "phone" : ""
      return ["name": device.name ?? "Bluetooth device", "connected": device.isConnected(), "kind": kind]
    }
  }

  // Magic Keyboard, Mouse and Trackpad report BatteryPercent in the I/O Registry; plus this Mac's own battery.
  static func batteries() -> [[String: Any]] {
    var result: [[String: Any]] = []
    var iterator = io_iterator_t()
    if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleDeviceManagementHIDEventService"), &iterator) == KERN_SUCCESS {
      var service = IOIteratorNext(iterator)
      while service != 0 {
        let level = IORegistryEntryCreateCFProperty(service, "BatteryPercent" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
        let name = IORegistryEntryCreateCFProperty(service, "Product" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String ?? "Device"
        if let level, !result.contains(where: { $0["name"] as? String == name }) {
          let lower = name.lowercased()
          result.append(["name": name, "level": level, "connected": true, "charging": false, "kind": lower.contains("keyboard") ? "keyboard" : lower.contains("mouse") || lower.contains("trackpad") ? "mouse" : "other"])
        }
        IOObjectRelease(service); service = IOIteratorNext(iterator)
      }
      IOObjectRelease(iterator)
    }
    if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
      for source in sources {
        guard let details = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any], details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let level = details[kIOPSCurrentCapacityKey] as? Int else { continue }
        result.append(["name": Host.current().localizedName ?? "This Mac", "level": level, "connected": true, "charging": details[kIOPSIsChargingKey] as? Bool == true, "kind": "laptop"])
      }
    }
    return result
  }
}

// MARK: - Stats (scripts/pc-stats.ps1)

enum StatsHelper {
  static var sentIcons = Set<String>()
  static let gpuName: String = {
    var size = 0; sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var chars = [CChar](repeating: 0, count: max(1, size)); sysctlbyname("machdep.cpu.brand_string", &chars, &size, nil, 0)
    let cpu = String(cString: chars); return cpu.hasPrefix("Apple") ? "\(cpu) GPU" : "GPU"
  }()

  static func tick() {
    // The busiest apps: processes grouped by the app that owns them (memory in bytes, CPU in %).
    var groups: [String: (memory: Int, cpu: Double, app: NSRunningApplication)] = [:]
    let apps = Dictionary(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
    for line in Helpers.exec("/bin/ps", ["-Axo", "pid=,ppid=,pcpu=,rss="]).split(separator: "\n") {
      let fields = line.split(separator: " ", omittingEmptySubsequences: true)
      guard fields.count == 4, let pid = pid_t(fields[0]), let parent = pid_t(fields[1]), let cpu = Double(fields[2]), let rss = Int(fields[3]) else { continue }
      guard let app = apps[pid] ?? apps[parent] ?? responsible(pid).flatMap({ apps[$0] }), let name = app.localizedName else { continue }
      let current = groups[name] ?? (0, 0, app)
      groups[name] = (current.memory + rss * 1024, current.cpu + cpu, app)
    }
    let top = groups.sorted { $0.value.memory > $1.value.memory }.prefix(6)
    for (name, group) in top where !sentIcons.contains(name) {
      sentIcons.insert(name)
      if let icon = group.app.icon, let data = Icons.png(icon, size: 32) { Helpers.send(["icon": ["name": name, "data": data]]) }
    }
    Helpers.send(["apps": top.map { ["name": $0.key, "title": $0.key, "memory": $0.value.memory, "cpu": ($0.value.cpu * 10).rounded() / 10] }, "cpuTemp": NSNull()])
    if let gpu = gpu() { Helpers.send(["gpu": gpu]) }
  }

  // The process that macOS holds responsible (the app behind a helper process).
  static func responsible(_ pid: pid_t) -> pid_t? {
    typealias Responsible = @convention(c) (pid_t) -> pid_t
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
    let owner = unsafeBitCast(symbol, to: Responsible.self)(pid); return owner > 0 && owner != pid ? owner : nil
  }

  // GPU load from the accelerator's statistics in the I/O Registry.
  static func gpu() -> [String: Any]? {
    var iterator = io_iterator_t()
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iterator) }
    let service = IOIteratorNext(iterator); guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else { return nil }
    let used = (stats["In use system memory"] as? Int).map { $0 / 1_048_576 }
    return ["name": gpuName, "load": stats["Device Utilization %"] as? Int as Any? ?? NSNull(), "temperature": NSNull(), "memoryUsed": used as Any? ?? NSNull(), "memoryTotal": NSNull(), "power": NSNull()]
  }
}

// MARK: - Screen Time (scripts/screen-time.ps1)

enum ScreenTimeHelper {
  static func tick() {
    let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    let locked = Helpers.screenLocked
    let fullScreen = !locked && Helpers.fullScreenAppInFront
    var message: [String: Any] = ["active": !locked && (idle < 120 || fullScreen), "self": false]
    if let front = Helpers.frontWindow(), let app = NSRunningApplication(processIdentifier: front.pid) {
      message["process"] = (app.executableURL?.lastPathComponent ?? app.localizedName ?? "").lowercased()
      message["name"] = app.localizedName ?? ""
      message["self"] = app.bundleIdentifier == Bundle.main.bundleIdentifier
    }
    Helpers.send(message)
  }
}

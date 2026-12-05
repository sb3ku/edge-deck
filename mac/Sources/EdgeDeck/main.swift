import AppKit

// The same executable runs the app and, with --helper <name>, the small native
// helpers the Node.js service spawns (media, controls, stats, screen-time).
let arguments = CommandLine.arguments
if let index = arguments.firstIndex(of: "--helper"), index + 1 < arguments.count {
  Helpers.run(arguments[index + 1], Array(arguments.dropFirst(index + 2)))
  exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory) // menu bar app: no Dock icon
application.run()

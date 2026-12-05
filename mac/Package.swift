// swift-tools-version:5.9
// Edge Deck.app: the dashboard window, menu bar icon and native helpers around
// the Node.js service (main.cjs). Build the app with mac/build.sh.
import PackageDescription

let package = Package(
  name: "EdgeDeck",
  platforms: [.macOS(.v13)],
  targets: [
    .executableTarget(
      name: "EdgeDeck",
      path: "Sources/EdgeDeck",
      linkerSettings: ["WebKit", "CoreWLAN", "IOBluetooth", "CoreAudio", "AudioToolbox", "ServiceManagement", "UserNotifications", "CoreLocation", "IOKit"].map { .linkedFramework($0) }
    )
  ]
)

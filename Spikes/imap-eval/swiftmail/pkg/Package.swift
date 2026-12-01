// swift-tools-version: 6.2
// Throwaway evaluation spike for Cocoanetics/SwiftMail. Not part of the app.
import PackageDescription

let package = Package(
  name: "SwiftMailEval",
  // watchOS is declared only so WatchProbe can compile-check SwiftMail for watchOS.
  platforms: [.macOS(.v26), .watchOS(.v26)],
  products: [.library(name: "WatchProbe", targets: ["WatchProbe"])],
  dependencies: [
    // Tag 1.18.0. `exact: "1.18.0"` does not resolve: SwiftMail pins swift-nio-imap by revision,
    // and SwiftPM refuses a stable-version dependency on a package with unstable dependencies.
    .package(url: "https://github.com/Cocoanetics/SwiftMail", revision: "3b09f6e7de8273c19fb5c8f296cd2bdecc55c99e"),
    .package(url: "https://github.com/apple/swift-log.git", from: "1.11.0"),
    // Same revision SwiftMail pins; needed only for `Capability` values passed to enable().
    .package(url: "https://github.com/apple/swift-nio-imap", revision: "14ad3887dab9ca5aba38ee0ace18fddf40e9491f"),
  ],
  targets: [
    // xcodebuild -scheme WatchProbe -destination 'generic/platform=watchOS' build
    .target(name: "WatchProbe", dependencies: [.product(name: "SwiftMail", package: "SwiftMail")]),
    .executableTarget(
      name: "SwiftMailEval",
      dependencies: [
        .product(name: "SwiftMail", package: "SwiftMail"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOIMAP", package: "swift-nio-imap"),
      ]
    ),
  ]
)

// swift-tools-version: 6.2
// Throwaway evaluation program for apple/swift-nio-imap. Not part of the app.

import PackageDescription

let package = Package(
  name: "nio-imap-eval",
  platforms: [.macOS(.v26)],
  dependencies: [
    .package(url: "https://github.com/apple/swift-nio-imap.git", exact: "0.5.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
  ],
  targets: [
    .executableTarget(
      name: "nio-imap-eval",
      dependencies: [
        .product(name: "NIOIMAP", package: "swift-nio-imap"),
        .product(name: "IMAPCommands", package: "swift-nio-imap"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ]
    )
  ],
  swiftLanguageModes: [.v6]
)

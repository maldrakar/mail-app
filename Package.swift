// swift-tools-version: 6.2

import PackageDescription

let strictSettings: [SwiftSetting] = [
  .treatAllWarnings(as: .error)
]

let package = Package(
  name: "mail-app",
  platforms: [
    .macOS(.v26),
    .iOS(.v26),
    .watchOS(.v26),
  ],
  products: [
    .library(name: "MailEngine", targets: ["MailEngine"]),
    .library(name: "MailIMAP", targets: ["MailIMAP"]),
    .library(name: "MailModel", targets: ["MailModel"]),
    .library(name: "MailStore", targets: ["MailStore"]),
  ],
  dependencies: [
    .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    // Pinned exactly (0016): 0.x, upgraded deliberately with the integration tests as the check.
    .package(url: "https://github.com/apple/swift-nio-imap.git", exact: "0.5.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
    // Already in the graph through swift-nio-imap; used directly to read certificate names.
    .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
  ],
  targets: [
    .target(
      name: "MailEngine",
      swiftSettings: strictSettings
    ),
    .target(
      name: "MailIMAP",
      dependencies: [
        "MailModel",
        .product(name: "NIOIMAP", package: "swift-nio-imap"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
        .product(name: "NIOTLS", package: "swift-nio"),
        .product(name: "SwiftASN1", package: "swift-asn1"),
      ],
      swiftSettings: strictSettings
    ),
    .target(
      name: "MailModel",
      swiftSettings: strictSettings
    ),
    .target(
      name: "MailStore",
      dependencies: [
        "MailModel",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailEngineTests",
      dependencies: ["MailEngine"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailIMAPTests",
      dependencies: [
        "MailIMAP",
        "MailModel",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailIMAPIntegrationTests",
      dependencies: [
        "MailIMAP",
        "MailModel",
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailModelTests",
      dependencies: ["MailModel"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailStoreTests",
      dependencies: [
        "MailModel",
        "MailStore",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: strictSettings
    ),
  ],
  swiftLanguageModes: [.v6]
)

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
    .library(name: "MailModel", targets: ["MailModel"]),
    .library(name: "MailStore", targets: ["MailStore"]),
  ],
  dependencies: [
    .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1")
  ],
  targets: [
    .target(
      name: "MailEngine",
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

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
    .library(name: "MailEngine", targets: ["MailEngine"])
  ],
  targets: [
    .target(
      name: "MailEngine",
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailEngineTests",
      dependencies: ["MailEngine"],
      swiftSettings: strictSettings
    ),
  ],
  swiftLanguageModes: [.v6]
)

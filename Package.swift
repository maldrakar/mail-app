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
    // The command-line client (0014). Its name is the owner's open decision; it is also kept in
    // AppIdentity.name (Sources/MailCLI).
    .executable(name: "mail-app", targets: ["mail-app"]),
    // The macOS app's screens: their state and logic (portable) and their views (Apple-only).
    // The app itself is the Xcode project in App/ (0019).
    .library(name: "MailAppModel", targets: ["MailAppModel"]),
    .library(name: "MailAppUI", targets: ["MailAppUI"]),
    .library(name: "MailCredentials", targets: ["MailCredentials"]),
    .library(name: "MailCredentialsKeychain", targets: ["MailCredentialsKeychain"]),
    .library(name: "MailEngine", targets: ["MailEngine"]),
    .library(name: "MailContent", targets: ["MailContent"]),
    .library(name: "MailContentApple", targets: ["MailContentApple"]),
    .library(name: "MailIMAP", targets: ["MailIMAP"]),
    .library(name: "MailModel", targets: ["MailModel"]),
    .library(name: "MailProvider", targets: ["MailProvider"]),
    .library(name: "MailProviderIMAP", targets: ["MailProviderIMAP"]),
    .library(name: "MailSMTP", targets: ["MailSMTP"]),
    .library(name: "MailStore", targets: ["MailStore"]),
    .library(name: "MailSync", targets: ["MailSync"]),
    .library(name: "MailTrace", targets: ["MailTrace"]),
    .library(name: "MailTraceSignpost", targets: ["MailTraceSignpost"]),
    .library(name: "MailTransport", targets: ["MailTransport"]),
  ],
  dependencies: [
    .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    // Pinned exactly (0016): 0.x, upgraded deliberately with the integration tests as the check.
    .package(url: "https://github.com/apple/swift-nio-imap.git", exact: "0.5.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
    // Already in the graph through swift-nio-imap; used directly to read certificate names.
    .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
    // Argument parsing for the command-line client. Apache-2.0.
    .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
    // HTML parsing for the sanitiser (0021). MIT. Pinned exactly and upgraded deliberately, like
    // swift-nio-imap (0016), with the sanitiser's tests as the check.
    .package(url: "https://github.com/scinfu/SwiftSoup.git", exact: "2.14.5"),
  ],
  targets: [
    // The command-line client: a thin entry point over MailCLI.
    .executableTarget(
      name: "mail-app",
      dependencies: ["MailCLI"],
      swiftSettings: strictSettings
    ),
    // The command-line client's commands and output, unit-testable with an injected
    // environment. Portable; holds no mail logic of its own (0014).
    .target(
      name: "MailCLI",
      dependencies: [
        "MailContent", "MailContentApple", "MailCredentials", "MailCredentialsKeychain",
        "MailEngine", "MailModel", "MailProvider", "MailProviderIMAP", "MailStore", "MailSync",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: strictSettings
    ),
    // The state and logic of the app's screens, observable (Observation, no SwiftUI). Portable:
    // built and tested on Linux like the core (0019).
    .target(
      name: "MailAppModel",
      dependencies: [
        "MailContent", "MailCredentials", "MailEngine", "MailModel", "MailProvider", "MailStore",
        "MailSync", "MailTrace",
      ],
      swiftSettings: strictSettings
    ),
    // The app's SwiftUI views over MailAppModel, the web view that shows a message (0009), and
    // its live environment (the Keychain, the app's container, the system's charsets).
    // Apple-only: its sources compile to nothing without SwiftUI.
    .target(
      name: "MailAppUI",
      dependencies: [
        "MailAppModel", "MailContent", "MailContentApple", "MailCredentials",
        "MailCredentialsKeychain", "MailEngine", "MailModel", "MailTrace", "MailTraceSignpost",
      ],
      swiftSettings: strictSettings
    ),
    // The facade apps and the command-line client use: accounts with their credentials, sync,
    // status, reading a message. Portable; builds IMAP providers for real accounts.
    .target(
      name: "MailEngine",
      dependencies: [
        "MailContent", "MailCredentials", "MailModel", "MailProvider", "MailProviderIMAP",
        "MailStore", "MailSync", "MailTrace",
      ],
      swiftSettings: strictSettings
    ),
    // The sync engine proper: keeps the store equal to the server through the provider
    // interface only. Portable, no IMAP types.
    .target(
      name: "MailSync",
      dependencies: ["MailModel", "MailProvider", "MailStore", "MailTrace"],
      swiftSettings: strictSettings
    ),
    // Reading a stored message (0021): MIME parsing, transfer encodings, charsets, header text,
    // HTML sanitising. Portable, no Apple API and no NIO.
    .target(
      name: "MailContent",
      dependencies: [
        "MailModel",
        .product(name: "SwiftSoup", package: "SwiftSoup"),
      ],
      swiftSettings: strictSettings
    ),
    // The charsets MailContent's built-in tables lack, decoded with the system's converters
    // (0021). Apple-only: its sources compile to nothing without Darwin.
    .target(
      name: "MailContentApple",
      dependencies: ["MailContent"],
      swiftSettings: strictSettings,
      linkerSettings: [
        .linkedLibrary(
          "iconv", .when(platforms: [.macOS, .macCatalyst, .iOS, .watchOS, .tvOS, .visionOS]))
      ]
    ),
    .target(
      name: "MailIMAP",
      dependencies: [
        "MailContent",
        "MailModel",
        "MailTransport",
        .product(name: "NIOIMAP", package: "swift-nio-imap"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ],
      swiftSettings: strictSettings
    ),
    // The SMTP submission client (0025): STARTTLS and implicit TLS, AUTH, the message streamed
    // from a file, results classified for the outbox (0026). Portable.
    .target(
      name: "MailSMTP",
      dependencies: [
        "MailTransport",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
        .product(name: "NIOTLS", package: "swift-nio"),
      ],
      swiftSettings: strictSettings
    ),
    // What the mail protocol clients share to open a connection (0025): TLS with its trust roots
    // and server-name check, connecting with a timeout, and the timeout clock. Portable.
    .target(
      name: "MailTransport",
      dependencies: [
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
        .product(name: "NIOTLS", package: "swift-nio"),
        .product(name: "SwiftASN1", package: "swift-asn1"),
      ],
      swiftSettings: strictSettings
    ),
    // Test data and doubles shared by the transport's and the IMAP client's tests: test
    // certificates, a seeded random generator, and a timeout clock moved by hand.
    .target(
      name: "MailTransportTestSupport",
      dependencies: [
        "MailTransport",
        .product(name: "NIOCore", package: "swift-nio"),
      ],
      swiftSettings: strictSettings
    ),
    // What the opt-in measurement tests share: their report and JSON lines, the generated store
    // (seeded headers), peak memory and processor time. Portable.
    .target(
      name: "MailMeasurementSupport",
      dependencies: ["MailModel", "MailStore", "MailTrace"],
      swiftSettings: strictSettings
    ),
    .target(
      name: "MailModel",
      swiftSettings: strictSettings
    ),
    // The provider interface the sync engine codes against (0005). Portable, no IMAP types.
    .target(
      name: "MailProvider",
      dependencies: ["MailModel"],
      swiftSettings: strictSettings
    ),
    // The IMAP implementation of the provider interface, on top of MailIMAP.
    .target(
      name: "MailProviderIMAP",
      dependencies: [
        "MailCredentials", "MailIMAP", "MailModel", "MailProvider", "MailSMTP", "MailTransport",
      ],
      swiftSettings: strictSettings
    ),
    // A scripted fake provider for tests of code that uses the provider interface.
    .target(
      name: "MailProviderTestSupport",
      dependencies: ["MailModel", "MailProvider"],
      swiftSettings: strictSettings
    ),
    // The credential store interface and an in-memory implementation (0012). Portable.
    .target(
      name: "MailCredentials",
      dependencies: ["MailModel"],
      swiftSettings: strictSettings
    ),
    // The Keychain credential store. Apple-only: its sources compile to nothing without Security.
    .target(
      name: "MailCredentialsKeychain",
      dependencies: ["MailCredentials", "MailModel"],
      swiftSettings: strictSettings
    ),
    // Marks for measurements and Instruments: the tracer interface, its points, a recording
    // tracer, and the measurements' JSON-line form. Portable, no dependencies.
    .target(
      name: "MailTrace",
      swiftSettings: strictSettings
    ),
    // The app's tracer: marks as signposts. Apple-only: its sources compile to nothing without os.
    .target(
      name: "MailTraceSignpost",
      dependencies: ["MailTrace"],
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
    // A development tool, not part of the app: compares the ratio budgets of record 0028
    // (docs/performance-budgets.txt) with the measurements' JSON lines, for the scheduled
    // workflow and local runs. Portable, Foundation only.
    .executableTarget(
      name: "performance-budgets",
      dependencies: ["PerformanceBudgets"],
      swiftSettings: strictSettings
    ),
    .target(
      name: "PerformanceBudgets",
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "PerformanceBudgetsTests",
      dependencies: ["PerformanceBudgets"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailAppModelTests",
      dependencies: [
        "MailAppModel", "MailContent", "MailContentApple", "MailCredentials", "MailEngine",
        "MailMeasurementSupport", "MailModel", "MailProvider", "MailProviderTestSupport",
        "MailStore", "MailSync", "MailTrace",
        // To hold a write transaction from a second connection while the store opens.
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: strictSettings
    ),
    // The web view's configuration, content rules and navigation policy (0009), without loading
    // a page. Apple-only: empty without WebKit. `MailWebViewLoadTests` in it loads pages and
    // runs only with MAIL_WEBVIEW_TESTS=1.
    .testTarget(
      name: "MailAppUITests",
      dependencies: ["MailAppModel", "MailAppUI"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailEngineTests",
      dependencies: [
        "MailContent", "MailCredentials", "MailEngine", "MailModel", "MailProvider",
        "MailProviderTestSupport", "MailStore", "MailSync",
      ],
      swiftSettings: strictSettings
    ),
    // Run only by scripts/integration.sh, against the local test server (skipped without it).
    .testTarget(
      name: "MailEngineIntegrationTests",
      dependencies: [
        "MailCredentials", "MailEngine", "MailModel", "MailProvider", "MailProviderIMAP",
        "MailStore",
        "MailSync",
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailCLITests",
      dependencies: [
        "MailCLI", "MailContentApple", "MailCredentials", "MailEngine", "MailModel", "MailProvider",
        "MailProviderTestSupport", "MailStore", "MailSync",
        // To hold a write transaction from a second connection (concurrent use).
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: strictSettings
    ),
    // Run only by scripts/integration.sh: drives the built executable against the test server.
    .testTarget(
      name: "MailCLIIntegrationTests",
      dependencies: [],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailSyncTests",
      dependencies: [
        "MailModel", "MailProvider", "MailProviderTestSupport", "MailStore", "MailSync",
        "MailTrace",
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailContentTests",
      dependencies: [
        "MailContent", "MailMeasurementSupport", "MailModel",
        // To parse the sanitiser's output again and check the tree.
        .product(name: "SwiftSoup", package: "SwiftSoup"),
      ],
      swiftSettings: strictSettings
    ),
    // The system's charset decoder. Apple-only: empty without Darwin.
    .testTarget(
      name: "MailContentAppleTests",
      dependencies: ["MailContent", "MailContentApple", "MailModel"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailIMAPTests",
      dependencies: [
        "MailContent",
        "MailIMAP",
        "MailModel",
        "MailTransport",
        "MailTransportTestSupport",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailSMTPTests",
      dependencies: [
        "MailSMTP",
        "MailTransport",
        "MailTransportTestSupport",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOEmbedded", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
        .product(name: "NIOTLS", package: "swift-nio"),
      ],
      swiftSettings: strictSettings
    ),
    // Run only by scripts/integration.sh, against the local test server's submission service
    // (skipped without it).
    .testTarget(
      name: "MailSMTPIntegrationTests",
      dependencies: ["MailSMTP"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailTransportTests",
      dependencies: [
        "MailTransport",
        "MailTransportTestSupport",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOEmbedded", package: "swift-nio"),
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
      name: "MailProviderTests",
      dependencies: ["MailModel", "MailProvider", "MailProviderTestSupport"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailProviderIMAPTests",
      dependencies: [
        "MailCredentials", "MailIMAP", "MailModel", "MailProvider", "MailProviderIMAP", "MailSMTP",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
      ],
      swiftSettings: strictSettings
    ),
    // Run only by scripts/integration.sh, against the local test server (skipped without it).
    .testTarget(
      name: "MailProviderIntegrationTests",
      dependencies: [
        "MailCredentials", "MailIMAP", "MailModel", "MailProvider", "MailProviderIMAP", "MailSMTP",
        "MailStore",
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailCredentialsTests",
      dependencies: ["MailCredentials", "MailModel"],
      swiftSettings: strictSettings
    ),
    // Opt-in (MAIL_KEYCHAIN_TESTS=1): touches the login keychain of the machine running it.
    .testTarget(
      name: "MailCredentialsKeychainTests",
      dependencies: ["MailCredentials", "MailCredentialsKeychain", "MailModel"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailModelTests",
      dependencies: ["MailModel"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "MailTraceTests",
      dependencies: ["MailTrace"],
      swiftSettings: strictSettings
    ),
    // The signpost tracer. Apple-only: empty without os. `SignpostCostMeasurementTests` in it
    // runs only with MAIL_TRACE_MEASURE=1.
    .testTarget(
      name: "MailTraceSignpostTests",
      dependencies: ["MailTrace", "MailTraceSignpost"],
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

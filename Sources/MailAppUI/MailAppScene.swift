// Apple-only (0019): without SwiftUI (Linux) this module is empty.
#if canImport(SwiftUI)
  import AppKit
  import Foundation
  import MailAppModel
  import MailContentApple
  import MailCredentialsKeychain
  import SwiftUI

  /// The app's scene: one window with the accounts, their mailboxes and the messages of the
  /// selected one. Opening it opens the store and starts sync. The app's entry point (in
  /// `App/`) shows it and holds nothing else.
  public struct MailAppScene: Scene {
    @State private var model: AppModel

    /// Creates the scene on `environment`, by default the app's live one.
    public init(environment: MailAppEnvironment = .live()) {
      let model = AppModel(environment: environment)
      _model = State(initialValue: model)
      Self.removeOnQuit(environment.openedAttachmentsDirectory, of: model)
    }

    /// The folders already set to be removed when the app quits.
    @MainActor private static var removedOnQuit: Set<URL> = []

    /// Removes `folder`'s temporary copies of opened attachments when the app quits, even with
    /// no window open: all of them while `model` (the first model made, the one the scene's
    /// state keeps) holds the store's lock, otherwise its own only
    /// (``MailAppModel/AppModel/removeOpenedAttachmentCopies()``). The first start of sync
    /// removes what an earlier run left.
    @MainActor private static func removeOnQuit(_ folder: URL?, of model: AppModel) {
      guard let folder, removedOnQuit.insert(folder).inserted else { return }
      NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated { model.removeOpenedAttachmentCopies() }
      }
    }

    public var body: some Scene {
      // A fixed identifier: without one, the saved window state is keyed by the view's type,
      // and an update that changes the type opens no window at the next launch. It keeps the
      // name it had when the window listed accounts only, so that saved state still matches.
      WindowGroup(id: "accounts") {
        MainView(model: model)
          .task { await model.open() }
          .frame(minWidth: 760, minHeight: 400)
      }
      .defaultSize(width: 1_000, height: 640)
      .commands { MessageCommands() }
    }
  }

  extension MailAppEnvironment {
    /// The app's environment: the store in the Application Support directory of the app's
    /// container (the app is sandboxed, 0019), secrets in the login keychain, servers over IMAP,
    /// the charsets the built-in tables lack decoded by the system (`SystemCharsetDecoder`).
    ///
    /// The data directory is named after the bundle identifier, so it is never the
    /// command-line client's (`mail-app`), even outside the sandbox. A process that is not
    /// sandboxed (a build without entitlements, such as the unsigned CI build) opens no store
    /// at all: its Application Support directory is the user's own, shared with every program.
    /// The sandbox is detected by `APP_SANDBOX_CONTAINER_ID`, which macOS sets in the
    /// environment of every sandboxed app.
    ///
    /// The Keychain items' service is the bundle identifier followed by `.accounts`. The app is
    /// signed ad hoc and has no keychain access group, so it cannot use the data protection
    /// keychain or iCloud Keychain (0012's defaults); its items stay in this Mac's login
    /// keychain, as the command-line client's do.
    public static func live(
      bundle: Bundle = .main,
      processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MailAppEnvironment {
      let identifier = bundle.bundleIdentifier ?? ""
      let credentials = KeychainCredentialStore(
        configuration: KeychainConfiguration(
          service: "\(identifier).accounts", synchronizable: false,
          useDataProtectionKeychain: false))
      let store: StoreLocation
      var openedAttachments: URL?
      if identifier.isEmpty {
        store = .unavailable(reason: "the app has no bundle identifier")
      } else if processEnvironment["APP_SANDBOX_CONTAINER_ID", default: ""].isEmpty {
        store = .unavailable(
          reason: "the app is not running sandboxed, so it keeps no data (was it built without "
            + "its entitlements?)")
      } else {
        store = .directory(
          URL.applicationSupportDirectory.appendingPathComponent(identifier, isDirectory: true))
        // The container's own temporary folder (Data/tmp in the container); `.noindex` keeps
        // the copies out of Spotlight.
        openedAttachments = FileManager.default.temporaryDirectory.appendingPathComponent(
          "Opened Attachments.noindex", isDirectory: true)
      }
      var environment = MailAppEnvironment(store: store, credentialStore: credentials)
      environment.openedAttachmentsDirectory = openedAttachments
      environment.additionalCharsets = SystemCharsetDecoder()
      return environment
    }
  }
#endif

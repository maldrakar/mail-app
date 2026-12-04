// Apple-only (0019): without SwiftUI (Linux) this module is empty.
#if canImport(SwiftUI)
  import Foundation
  import MailAppModel
  import MailCredentialsKeychain
  import SwiftUI

  /// The app's scene: one window listing the accounts. The app's entry point (in `App/`) shows
  /// it and holds nothing else.
  public struct MailAppScene: Scene {
    @State private var model: AppModel

    /// Creates the scene on `environment`, by default the app's live one.
    public init(environment: MailAppEnvironment = .live()) {
      _model = State(initialValue: AppModel(environment: environment))
    }

    public var body: some Scene {
      WindowGroup {
        AccountsView(model: model)
          .task { await model.open() }
          .frame(minWidth: 420, minHeight: 300)
      }
      .defaultSize(width: 640, height: 440)
    }
  }

  extension MailAppEnvironment {
    /// The name of the app's data directory inside its Application Support directory.
    static let dataDirectoryName = "mail-app"

    /// The app's environment: the store in the Application Support directory of the app's
    /// container (the app is sandboxed, 0019), secrets in the login keychain, servers over IMAP.
    ///
    /// The Keychain items' service is the bundle identifier followed by `.accounts`. The app is
    /// signed ad hoc and has no keychain access group, so it cannot use the data protection
    /// keychain or iCloud Keychain (0012's defaults); its items stay in this Mac's login
    /// keychain, as the command-line client's do.
    public static func live(bundle: Bundle = .main) -> MailAppEnvironment {
      let identifier = bundle.bundleIdentifier ?? dataDirectoryName
      let directory = URL.applicationSupportDirectory.appendingPathComponent(
        dataDirectoryName, isDirectory: true)
      let credentials = KeychainCredentialStore(
        configuration: KeychainConfiguration(
          service: "\(identifier).accounts", synchronizable: false,
          useDataProtectionKeychain: false))
      return MailAppEnvironment(store: .directory(directory), credentialStore: credentials)
    }
  }
#endif

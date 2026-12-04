import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailStore
import Observation

/// The app's state: the local store and the accounts in it (every one of them, 0011).
///
/// The store is opened away from the main actor (``open()``); nothing here blocks it. Views
/// observe ``storeState`` and ``accounts``, and add accounts through an ``AddAccountForm``.
/// Sync is not started yet: the app lists and adds accounts only.
@MainActor
@Observable
public final class AppModel {
  /// Where opening the store stands.
  public enum StoreState: Hashable, Sendable {
    /// ``open()`` was not called yet.
    case closed
    /// The store is being opened.
    case opening
    /// The store is open and ``accounts`` lists its accounts.
    case open
    /// Opening or reading the store failed; ``open()`` tries again.
    case failed(String)
  }

  /// Where opening the store stands.
  public private(set) var storeState = StoreState.closed
  /// The stored accounts, in the order they were added.
  public private(set) var accounts: [Account] = []

  @ObservationIgnored private let environment: MailAppEnvironment
  @ObservationIgnored private var engine: MailEngine?
  @ObservationIgnored private var opening: Task<MailEngine, any Error>?
  /// The sign-ins whose add is under way, from before the stored accounts are read until the
  /// add ends: a second add of the same sign-in is refused while the first runs.
  @ObservationIgnored private var signInsBeingAdded: Set<SignIn> = []

  /// Creates the model; nothing is opened until ``open()``.
  public init(environment: MailAppEnvironment) {
    self.environment = environment
  }

  /// Opens the store (once) and lists its accounts. Calls while it opens wait for the same
  /// open; after a failure, the next call tries again.
  public func open() async {
    do {
      _ = try await openedEngine()
      try await reloadAccounts()
    } catch {
      storeState = .failed(AddAccountFailure(storing: error).message)
    }
  }

  /// A new, empty form to add an account with.
  public func makeAddAccountForm() -> AddAccountForm {
    AddAccountForm(model: self)
  }

  /// The engine on the opened store, opening it first when needed.
  private func openedEngine() async throws -> MailEngine {
    if let engine { return engine }
    let task: Task<MailEngine, any Error>
    if let opening {
      task = opening
    } else {
      storeState = .opening
      let environment = environment
      task = Task {
        let database = try await environment.openDatabase()
        return MailEngine(
          database: database, credentialStore: environment.credentialStore,
          providerFactory: { [credentials = environment.credentialStore] account in
            environment.makeProvider(account, credentials)
          },
          bodiesDirectory: environment.dataDirectory)
      }
      opening = task
    }
    do {
      let opened = try await task.value
      if engine == nil { engine = opened }
      opening = nil
      return engine ?? opened
    } catch {
      opening = nil
      throw error
    }
  }

  private func reloadAccounts() async throws {
    guard let engine else { return }
    accounts = try await engine.accounts()
    storeState = .open
  }

  /// Adds `account` with `secret` after checking that it signs in, as the command-line
  /// client's `account add` does: an account already added is refused before anything else;
  /// the secret is tried through a credential store of its own and stored (in the environment's
  /// credential store) only once the server accepted it, together with the account.
  ///
  /// The command-line client holds the data directory's lock from its duplicate check to its
  /// write; here, on the main actor, the sign-in is marked as being added before the stored
  /// accounts are read (before any suspension), and unmarked when the add ends however it
  /// ends. A second add of the same sign-in meanwhile is refused as being added; one that
  /// starts after the first ended reads the accounts after the first one's write.
  func add(_ account: Account, secret: AccountSecret, preset: ProviderPreset?)
    async throws(AddAccountFailure)
  {
    let server = Self.serverName(account.incoming)
    let signIn = SignIn(account)
    guard signInsBeingAdded.insert(signIn).inserted else {
      throw .beingAdded(email: account.emailAddress, server: account.incoming.host)
    }
    defer { signInsBeingAdded.remove(signIn) }
    let engine: MailEngine
    let existing: [Account]
    do {
      engine = try await openedEngine()
      existing = try await engine.accounts()
    } catch {
      throw AddAccountFailure(storing: error)
    }
    if existing.contains(where: { Self.signsInTheSame($0, account) }) {
      throw .alreadyAdded(email: account.emailAddress, server: account.incoming.host)
    }

    let probe = InMemoryCredentialStore([account.id: secret])
    do {
      _ = try await MailEngine.checkSignIn(environment.makeProvider(account, probe))
    } catch let error as MailProviderError {
      throw AddAccountFailure(error, server: server, hint: preset?.signInHint)
    } catch is CancellationError {
      throw .cancelled
    } catch {
      throw .refused(server: server, detail: String(describing: error))
    }

    do {
      try await engine.addAccount(account, secret: secret)
    } catch {
      throw AddAccountFailure(storing: error)
    }
    do {
      try await reloadAccounts()
    } catch {
      storeState = .failed(AddAccountFailure(storing: error).message)
    }
  }

  /// Whether two accounts are the same sign-in: one address on one server as one user.
  static func signsInTheSame(_ one: Account, _ other: Account) -> Bool {
    SignIn(one) == SignIn(other)
  }

  /// What makes two accounts the same: the address and the server's name in any case, and the
  /// user name as it is (user names may be case sensitive).
  struct SignIn: Hashable {
    let emailAddress: String
    let host: String
    let username: String

    init(_ account: Account) {
      emailAddress = account.emailAddress.lowercased()
      host = account.incoming.host.lowercased()
      username = account.incoming.username
    }
  }

  /// "host:port".
  static func serverName(_ settings: ServerSettings) -> String {
    "\(settings.host):\(settings.port)"
  }

  /// How an account's incoming server is shown: "imap.example.com:993, TLS".
  public static func serverLabel(_ account: Account) -> String {
    let security =
      switch account.incoming.security {
      case .tls: "TLS"
      case .startTLS: "STARTTLS"
      case .none: "no encryption"
      }
    return "\(serverName(account.incoming)), \(security)"
  }

  /// The name of an account's provider: a preset's title, or "IMAP".
  public static func providerTitle(_ account: Account) -> String {
    ProviderPreset.of(account.providerKind)?.title ?? "IMAP"
  }
}

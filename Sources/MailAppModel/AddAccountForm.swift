import Foundation
import MailCredentials
import MailEngine
import MailModel
import Observation

/// The form that adds an account with a password or an app password: the same provider
/// presets as the command-line client, or any IMAP server.
///
/// ``submit()`` checks the form, signs in once to the server, and only then stores the account
/// and its secret (``AppModel``). Nothing is stored when the sign-in fails.
@MainActor
@Observable
public final class AddAccountForm: Identifiable {
  /// Which server the account uses.
  public enum ServerChoice: Hashable, Sendable {
    /// The preset matching the address's domain, or the server details when none does.
    case automatic
    /// A provider preset.
    case preset(ProviderPreset)
    /// Any IMAP server, from the server details.
    case other
  }

  /// Something in the form that must change before it can be submitted.
  public enum Problem: Hashable, Sendable {
    case emailMissing
    case emailInvalid
    case passwordMissing
    case hostMissing
    case portOutOfRange
    /// No encryption is allowed only for a server on this computer.
    case unencryptedNotLocal

    /// What to show people.
    public var message: String {
      switch self {
      case .emailMissing: "Enter the account's email address."
      case .emailInvalid: "This is not an email address."
      case .passwordMissing: "Enter the password."
      case .hostMissing: "Enter the IMAP server's name."
      case .portOutOfRange: "The port must be between 1 and 65535."
      case .unencryptedNotLocal:
        "Without encryption the password is sent in the clear; this is allowed only for a "
          + "server on this computer (localhost)."
      }
    }

    /// Whether the problem is only that something was not entered yet.
    public var isMissingValue: Bool {
      switch self {
      case .emailMissing, .passwordMissing, .hostMissing: true
      default: false
      }
    }
  }

  /// Where the form stands.
  public enum State: Hashable, Sendable {
    /// Being filled in.
    case editing
    /// Signing in to the server.
    case checking
    /// The last submit failed; nothing was stored. Editing and submitting again is possible.
    case failed(AddAccountFailure)
    /// The account was added.
    case added(Account)
  }

  /// The account's email address.
  public var emailAddress = ""
  /// The name shown for the account; the address when empty.
  public var displayName = ""
  /// Which server the account uses.
  public var server = ServerChoice.automatic
  /// The IMAP server's host name, when no preset applies.
  public var host = ""
  /// The IMAP server's port, when no preset applies. Until it is set, it follows ``usesTLS``
  /// as the command-line client's default does: 993 with TLS, 143 without.
  public var port: Int {
    get { editedPort ?? (usesTLS ? 993 : 143) }
    set { editedPort = newValue }
  }
  /// The port as set, or `nil` for the default.
  private var editedPort: Int?
  /// Whether the connection to a server without a preset uses TLS (from its first byte).
  public var usesTLS = true
  /// The user name to sign in with; the address when empty.
  public var username = ""
  /// The password or app password. Kept in memory only until the account is added.
  public var password = ""

  /// Where the form stands.
  public private(set) var state = State.editing
  /// Whether a submit was tried, so that values not entered yet count as problems to show.
  public private(set) var triedToSubmit = false

  @ObservationIgnored private let model: AppModel

  init(model: AppModel) {
    self.model = model
  }

  /// The preset that applies: the chosen one, or the one matching the address.
  public var preset: ProviderPreset? {
    switch server {
    case .automatic: presetFromAddress
    case .preset(let preset): preset
    case .other: nil
    }
  }

  /// The preset matching the address's domain, whatever ``server`` is.
  public var presetFromAddress: ProviderPreset? { ProviderPreset.matching(email: trimmedEmail) }

  /// Every preset, for a choice of provider.
  public static var presets: [ProviderPreset] { ProviderPreset.all }

  /// Whether the server details (host, port, encryption) are needed: no preset applies.
  public var needsServerDetails: Bool { preset == nil }

  /// What the password field is called: "App password" for providers that need one.
  public var passwordTitle: String {
    preset?.usesAppPassword == true ? "App password" : "Password"
  }

  /// Everything that must change before the form can be submitted.
  public var problems: [Problem] {
    var problems: [Problem] = []
    let email = trimmedEmail
    if email.isEmpty {
      problems.append(.emailMissing)
    } else if !Self.looksLikeAnAddress(email) {
      problems.append(.emailInvalid)
    }
    if needsServerDetails {
      let host = trimmedHost
      if host.isEmpty { problems.append(.hostMissing) }
      if !(1...65_535).contains(port) { problems.append(.portOutOfRange) }
      if !usesTLS, !host.isEmpty, !Self.isLoopback(host) {
        problems.append(.unencryptedNotLocal)
      }
    }
    if password.isEmpty { problems.append(.passwordMissing) }
    return problems
  }

  /// The problems to show now: values not entered yet only once a submit was tried.
  public var visibleProblems: [Problem] {
    triedToSubmit ? problems : problems.filter { !$0.isMissingValue }
  }

  /// Whether ``submit()`` can run now.
  public var canSubmit: Bool { problems.isEmpty && state != .checking && !isAdded }

  private var isAdded: Bool {
    if case .added = state { return true }
    return false
  }

  /// Checks the form, signs in to the server once, and adds the account with its secret.
  /// The result is in ``state``. Does nothing while a submit runs or after one succeeded.
  public func submit() async {
    guard state != .checking, !isAdded else { return }
    triedToSubmit = true
    guard problems.isEmpty else { return }
    let (account, secret) = makeAccount()
    let preset = preset
    state = .checking
    do {
      try await model.add(account, secret: secret, preset: preset)
      password = ""
      state = .added(account)
    } catch {
      state = .failed(error)
    }
  }

  /// The account and secret the form describes. Call only without ``problems``.
  func makeAccount() -> (Account, AccountSecret) {
    let email = trimmedEmail
    let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
    let signIn = user.isEmpty ? email : user
    let incoming: ServerSettings
    if let preset {
      incoming = ServerSettings(
        host: preset.incomingHost, port: 993, security: .tls, username: signIn)
    } else {
      incoming = ServerSettings(
        host: trimmedHost, port: port, security: usesTLS ? .tls : .none, username: signIn)
    }
    let account = Account(
      displayName: name.isEmpty ? email : name, emailAddress: email,
      providerKind: preset?.kind ?? .genericIMAP, incoming: incoming,
      // Not used before sending arrives (stage 3): a preset's documented settings, or none.
      outgoing: preset?.outgoing(username: signIn) ?? ProviderPreset.notSet(username: signIn))
    return (account, preset?.secret(password) ?? .password(password))
  }

  private var trimmedEmail: String {
    emailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var trimmedHost: String {
    host.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Something before and after one `@`, without spaces.
  static func looksLikeAnAddress(_ text: String) -> Bool {
    let parts = text.split(separator: "@", omittingEmptySubsequences: false)
    return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
      && !text.contains(where: \.isWhitespace)
  }

  static func isLoopback(_ host: String) -> Bool {
    ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
  }
}

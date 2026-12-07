import Foundation
import MailCredentials
import MailEngine
import MailModel
import Observation

/// The outgoing (SMTP) server's details as a form holds them: in the add-account form, when no
/// preset gives them or the user sets them by hand, and in an account's settings
/// (``OutgoingServerForm``).
public struct OutgoingServerFields: Hashable, Sendable {
  /// Something in the details that must change before they can be checked.
  public enum Problem: Hashable, Sendable {
    case hostMissing
    case portOutOfRange
    /// No encryption is allowed only for a server on this computer.
    case unencryptedNotLocal
    case passwordMissing

    /// What to show people.
    public var message: String {
      switch self {
      case .hostMissing: "Enter the outgoing (SMTP) server's name."
      case .portOutOfRange: "The outgoing server's port must be between 1 and 65535."
      case .unencryptedNotLocal:
        "Without encryption the password is sent in the clear; this is allowed only for an "
          + "outgoing server on this computer (localhost)."
      case .passwordMissing: "Enter the outgoing server's password."
      }
    }

    /// Whether the problem is only that something was not entered yet.
    public var isMissingValue: Bool { self == .hostMissing || self == .passwordMissing }
  }

  /// The server's host name.
  public var host = ""
  /// How the connection is secured: TLS from the first byte (port 465), or STARTTLS (587).
  public var security = ConnectionSecurity.tls
  /// The port; until it is set, it follows ``security``: 465 with TLS, 587 otherwise.
  public var port: Int {
    get { editedPort ?? Self.defaultPort(security) }
    set { editedPort = newValue }
  }
  private var editedPort: Int?
  /// The user name to sign in with; the incoming one when empty.
  public var username = ""
  /// Whether the outgoing server takes another password than the incoming one.
  public var usesSeparatePassword = false
  /// That password, kept in memory only until it is stored.
  public var password = ""

  /// Empty details, or those of `settings`.
  public init(_ settings: ServerSettings? = nil) {
    guard let settings, !settings.host.isEmpty else {
      username = settings?.username ?? ""
      return
    }
    host = settings.host
    security = settings.security
    username = settings.username
    if settings.port != Self.defaultPort(settings.security) { editedPort = settings.port }
  }

  /// The port a security implies by default.
  public static func defaultPort(_ security: ConnectionSecurity) -> Int {
    security == .tls ? 465 : 587
  }

  /// Whether a host was entered.
  public var hasHost: Bool { !trimmedHost.isEmpty }

  /// Everything that must change before the details can be checked.
  public var problems: [Problem] {
    var problems: [Problem] = []
    let host = trimmedHost
    if host.isEmpty { problems.append(.hostMissing) }
    if !(1...65_535).contains(port) { problems.append(.portOutOfRange) }
    if security == .none, !host.isEmpty, !AddAccountForm.isLoopback(host) {
      problems.append(.unencryptedNotLocal)
    }
    if usesSeparatePassword, password.isEmpty { problems.append(.passwordMissing) }
    return problems
  }

  /// The settings to store; the user name falls back to `defaultUsername`.
  public func settings(defaultUsername: String) -> ServerSettings {
    let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
    return ServerSettings(
      host: trimmedHost, port: port, security: security,
      username: user.isEmpty ? defaultUsername : user)
  }

  var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The form that sets an account's outgoing server from its settings: ``submit()`` signs in to
/// the server once (nothing is sent) and stores the details only when it accepts them.
@MainActor
@Observable
public final class OutgoingServerForm: Identifiable {
  /// Which password the account sends with.
  public enum PasswordChoice: Hashable, Sendable, CaseIterable {
    /// As stored now.
    case unchanged
    /// The account's password, the one it reads mail with.
    case sameAsIncoming
    /// Another password, entered here.
    case separate

    /// The choice's label.
    public var title: String {
      switch self {
      case .unchanged: "Keep the current password"
      case .sameAsIncoming: "Same as for receiving"
      case .separate: "A different password"
      }
    }
  }

  /// Where the form stands.
  public enum State: Hashable, Sendable {
    case editing
    /// Signing in to the server.
    case checking
    /// The last submit failed; nothing was stored.
    case failed(AddAccountFailure)
    /// The settings were checked and stored.
    case saved
  }

  /// The account whose outgoing server is set.
  public let account: Account
  /// The server's details.
  public var fields: OutgoingServerFields
  /// Which password the account sends with.
  public var passwordChoice = PasswordChoice.unchanged
  /// Where the form stands.
  public private(set) var state = State.editing
  /// Whether a submit was tried, so that values not entered yet count as problems to show.
  public private(set) var triedToSubmit = false

  @ObservationIgnored private let model: AppModel

  init(account: Account, model: AppModel) {
    self.account = account
    self.model = model
    fields = OutgoingServerFields(account.outgoing)
    if fields.username.isEmpty { fields.username = account.incoming.username }
  }

  /// Everything that must change before the form can be submitted.
  public var problems: [OutgoingServerFields.Problem] {
    var problems = fields.problems.filter { $0 != .passwordMissing }
    if passwordChoice == .separate, fields.password.isEmpty { problems.append(.passwordMissing) }
    return problems
  }

  /// The problems to show now: values not entered yet only once a submit was tried.
  public var visibleProblems: [OutgoingServerFields.Problem] {
    triedToSubmit ? problems : problems.filter { !$0.isMissingValue }
  }

  /// Whether ``submit()`` can run now.
  public var canSubmit: Bool { problems.isEmpty && state != .checking && state != .saved }

  /// Checks the server with the details and stores them when it accepts them; the result is in
  /// ``state``.
  public func submit() async {
    guard state != .checking, state != .saved else { return }
    triedToSubmit = true
    guard problems.isEmpty else { return }
    let password: OutgoingPassword =
      switch passwordChoice {
      case .unchanged: .unchanged
      case .sameAsIncoming: .sameAsIncoming
      case .separate:
        .separate(
          ProviderPreset.of(account.providerKind)?.secret(fields.password)
            ?? .password(fields.password))
      }
    state = .checking
    do {
      try await model.setOutgoingServer(
        fields.settings(defaultUsername: account.incoming.username), password: password,
        for: account)
      fields.password = ""
      state = .saved
    } catch {
      state = .failed(error)
    }
  }
}

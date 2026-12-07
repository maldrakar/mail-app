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
///
/// ## The outgoing server
/// A preset's outgoing server is used as the provider documents it. Without a preset, or when
/// the user sets it by hand (``setsOutgoingServer``), the form asks for it (``outgoing``): once
/// the account is added, the outgoing server is checked by signing in to it (nothing is sent)
/// and stored only when it accepts the details. Without a preset its host may be left empty,
/// to be set later in the account's settings. When that check fails, the account stays added
/// without an outgoing server: ``state`` is ``State/outgoingFailed(_:_:)``, and the next
/// ``submit()`` checks the outgoing server only.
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
    /// A problem of the outgoing server's details.
    case outgoing(OutgoingServerFields.Problem)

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
      case .outgoing(let problem): problem.message
      }
    }

    /// Whether the problem is only that something was not entered yet.
    public var isMissingValue: Bool {
      switch self {
      case .emailMissing, .passwordMissing, .hostMissing: true
      case .outgoing(let problem): problem.isMissingValue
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
    /// The account was added (with its outgoing server, when the form asked for one).
    case added(Account)
    /// The account was added; its outgoing server is being checked.
    case checkingOutgoing(Account)
    /// The account was added, but the check of its outgoing server failed and nothing of the
    /// outgoing server was stored. Submitting again checks the outgoing server only.
    case outgoingFailed(Account, AddAccountFailure)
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
  /// Whether the user sets the outgoing server by hand although a preset gives one.
  public var setsOutgoingServer = false
  /// The outgoing server's details, when the form asks for them (``asksForOutgoingServer``).
  public var outgoing = OutgoingServerFields()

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

  /// Whether the form asks for the outgoing server: no preset gives one, or the user sets it by
  /// hand.
  public var asksForOutgoingServer: Bool {
    guard let preset, !preset.outgoingHost.isEmpty else { return true }
    return setsOutgoingServer
  }

  /// Whether the outgoing server is checked and stored after the account is added: the form
  /// asks for it, and a host was entered (without a preset it may be left for later). Once the
  /// account was added and only its outgoing server is left, always.
  public var checksOutgoingServer: Bool {
    if addedWithoutOutgoingServer != nil { return true }
    return asksForOutgoingServer && (outgoing.hasHost || preset != nil)
  }

  /// Everything that must change before the form can be submitted. Once the account was added
  /// and only its outgoing server is left, the outgoing server's problems only (an emptied
  /// server name among them: "Set Up Later" leaves it for later).
  public var problems: [Problem] {
    let outgoingProblems =
      checksOutgoingServer ? outgoing.problems.map(Problem.outgoing) : []
    if addedWithoutOutgoingServer != nil { return outgoingProblems }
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
    return problems + outgoingProblems
  }

  /// The problems to show now: values not entered yet only once a submit was tried.
  public var visibleProblems: [Problem] {
    triedToSubmit ? problems : problems.filter { !$0.isMissingValue }
  }

  /// Whether ``submit()`` can run now.
  public var canSubmit: Bool { problems.isEmpty && !isBusy && !isAdded }

  /// Whether a submit runs.
  public var isBusy: Bool {
    switch state {
    case .checking, .checkingOutgoing: true
    default: false
    }
  }

  private var isAdded: Bool {
    if case .added = state { return true }
    return false
  }

  /// The account added before the check of its outgoing server failed.
  public var addedWithoutOutgoingServer: Account? {
    if case .outgoingFailed(let account, _) = state { return account }
    return nil
  }

  /// Checks the form, signs in to the server once, and adds the account with its secret; then
  /// checks and stores the outgoing server when the form asks for one. After a failed check of
  /// the outgoing server, checks that only. The result is in ``state``. Does nothing while a
  /// submit runs or after one succeeded.
  public func submit() async {
    guard !isBusy, !isAdded else { return }
    triedToSubmit = true
    guard problems.isEmpty else { return }
    if let account = addedWithoutOutgoingServer {
      await setOutgoingServer(of: account)
      return
    }
    let (account, secret) = makeAccount()
    let preset = preset
    let checksOutgoing = checksOutgoingServer
    state = .checking
    do {
      try await model.add(account, secret: secret, preset: preset)
      password = ""
    } catch {
      state = .failed(error)
      return
    }
    if checksOutgoing {
      await setOutgoingServer(of: account)
    } else {
      state = .added(account)
    }
  }

  /// Checks and stores the outgoing server of the added `account`.
  private func setOutgoingServer(of account: Account) async {
    state = .checkingOutgoing(account)
    let settings = outgoing.settings(defaultUsername: account.incoming.username)
    let password: OutgoingPassword =
      outgoing.usesSeparatePassword
      ? .separate(preset?.secret(outgoing.password) ?? .password(outgoing.password))
      : .unchanged
    do {
      try await model.setOutgoingServer(settings, password: password, for: account)
      outgoing.password = ""
      var updated = account
      updated.outgoing = settings
      state = .added(updated)
    } catch {
      state = .outgoingFailed(account, error)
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
    // A preset's documented outgoing server; one the form asks for is stored after its check.
    let outgoing =
      asksForOutgoingServer
      ? ProviderPreset.notSet(username: signIn)
      : preset?.outgoing(username: signIn) ?? ProviderPreset.notSet(username: signIn)
    let account = Account(
      displayName: name.isEmpty ? email : name, emailAddress: email,
      providerKind: preset?.kind ?? .genericIMAP, incoming: incoming, outgoing: outgoing)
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

  nonisolated static func isLoopback(_ host: String) -> Bool {
    ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
  }
}

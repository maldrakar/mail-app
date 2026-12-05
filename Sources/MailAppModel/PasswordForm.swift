import MailEngine
import MailModel
import Observation

/// The form that replaces the password of an account whose password was rejected (or is
/// missing): ``submit()`` signs in once with the new password and stores it only when the
/// server accepts it; the account then syncs again.
@MainActor
@Observable
public final class PasswordForm: Identifiable {
  /// Where the form stands.
  public enum State: Hashable, Sendable {
    /// Being filled in.
    case editing
    /// Signing in to the server.
    case checking
    /// The last submit failed; nothing was stored and the previous password stays.
    case failed(AddAccountFailure)
    /// The new password was stored.
    case updated
  }

  /// The account whose password is replaced.
  public let account: Account
  /// The new password or app password. Kept in memory only until it is stored.
  public var password = ""
  /// Where the form stands.
  public private(set) var state = State.editing

  @ObservationIgnored private let model: AppModel

  init(account: Account, model: AppModel) {
    self.account = account
    self.model = model
  }

  /// The provider's preset, when the account uses one.
  private var preset: ProviderPreset? { ProviderPreset.of(account.providerKind) }

  /// What the password field is called: "App password" for providers that need one.
  public var passwordTitle: String {
    preset?.usesAppPassword == true ? "App password" : "Password"
  }

  /// Whether ``submit()`` can run now.
  public var canSubmit: Bool { !password.isEmpty && state != .checking && state != .updated }

  /// Signs in once with ``password`` and stores it when the server accepts it. The result is in
  /// ``state``. Does nothing while a submit runs, after one succeeded, or without a password.
  public func submit() async {
    guard canSubmit else { return }
    let secret = preset?.secret(password) ?? .password(password)
    state = .checking
    do {
      try await model.updatePassword(of: account.id, secret: secret)
      password = ""
      state = .updated
    } catch {
      state = .failed(error)
    }
  }
}

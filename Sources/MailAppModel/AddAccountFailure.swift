import MailCredentials
import MailProvider
import MailStore

/// Why adding an account, or replacing its password, failed. Nothing was stored: no account,
/// no secret (a replaced password stays as it was). The message never contains the secret
/// (providers remove it from every error they report).
public enum AddAccountFailure: Error, Hashable, Sendable {
  /// The same address on the same server with the same user name is already added.
  case alreadyAdded(email: String, server: String)
  /// The same account is being added already (another form, or a submit that was cancelled
  /// while its sign-in went on); it can be submitted again once that has ended.
  case beingAdded(email: String, server: String)
  /// The server rejected the user name or password; `hint` says what the provider needs.
  case passwordRejected(server: String, hint: String?)
  /// The server could not be reached (host name, port, network).
  case unreachable(server: String, detail: String)
  /// The server was reached and answered with a failure that may pass.
  case serverUnavailable(server: String, detail: String)
  /// No secure connection: the certificate is not trusted or names another server.
  case insecureConnection(server: String, detail: String)
  /// The server lacks something the app needs.
  case unsupported(server: String, detail: String)
  /// The server refused the request for another reason.
  case refused(server: String, detail: String)
  /// The check was cancelled.
  case cancelled
  /// The Keychain could not store the secret.
  case credentialStore(String)
  /// The local store could not be opened, read or written.
  case store(String)

  /// What to show people.
  public var message: String {
    switch self {
    case .alreadyAdded(let email, let server):
      "\(email) on \(server) is already added."
    case .beingAdded(let email, let server):
      "\(email) on \(server) is being added already. Try again once that has finished."
    case .passwordRejected(let server, let hint):
      ["Sign-in to \(server) failed: the server rejected the user name or password.", hint]
        .compactMap { $0 }.joined(separator: " ")
    case .unreachable(let server, let detail):
      "Could not reach \(server): \(detail). Check the server name, the port and the network "
        + "connection."
    case .serverUnavailable(let server, let detail):
      "\(server) was reached, but \(detail). This is usually temporary; try again later."
    case .insecureConnection(let server, let detail):
      "A secure connection to \(server) could not be established: the server's certificate is "
        + "not trusted or names another server (\(detail))."
    case .unsupported(let server, let detail):
      "\(server) does not support what is needed: \(detail)."
    case .refused(let server, let detail):
      "\(server) refused the request: \(detail)."
    case .cancelled:
      "Cancelled."
    case .credentialStore(let detail):
      "The password could not be stored in the Keychain: \(detail)."
    case .store(let detail):
      "The local mail store could not be used: \(detail)."
    }
  }

  /// The failure of a sign-in check against `server`, from the provider's error.
  init(_ error: MailProviderError, server: String, hint: String?) {
    switch error.kind {
    case .authenticationRejected:
      self = .passwordRejected(server: server, hint: hint)
    case .transient where error.reportedByServer:
      self = .serverUnavailable(server: server, detail: error.detail)
    case .transient:
      self = .unreachable(server: server, detail: error.detail)
    case .secureConnectionFailed:
      self = .insecureConnection(server: server, detail: error.detail)
    case .unsupported:
      self = .unsupported(server: server, detail: error.detail)
    case .cancelled:
      self = .cancelled
    default:
      self = .refused(server: server, detail: error.detail)
    }
  }

  /// The failure of storing an account or its secret.
  init(storing error: any Error) {
    if error is CancellationError {
      self = .cancelled
    } else if let error = error as? CredentialStoreError {
      self = .credentialStore(error.description)
    } else if MailDatabase.isBusy(error) {
      self = .store(
        "another process kept it busy for more than \(Int(MailDatabase.busyTimeout)) seconds; "
          + "try again in a moment")
    } else {
      self = .store(String(describing: error))
    }
  }
}

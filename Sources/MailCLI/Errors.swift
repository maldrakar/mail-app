import MailCredentials
import MailProvider
import MailStore

/// The exit statuses of the client. Part of its documented interface (docs/cli.md).
public enum ExitStatus {
  /// Success.
  public static let success: Int32 = 0
  /// A failure: the network, the server, the store, or anything not listed below.
  public static let failure: Int32 = 1
  /// The user must act: a rejected password, a missing credential, an untrusted certificate,
  /// or something the server does not support.
  public static let needsAttention: Int32 = 2
  /// `verify` found a mailbox that does not match the server.
  public static let mismatch: Int32 = 3
  /// The command line was wrong (sysexits' EX_USAGE).
  public static let usage: Int32 = 64
  /// Interrupted (SIGINT or SIGTERM) before the work was done.
  public static let interrupted: Int32 = 130
}

/// A failure reported to the user: a stable code for scripts, a message for people, and the
/// exit status. Messages never contain a secret.
struct CLIError: Error, Hashable, Sendable {
  /// Stable codes, part of the JSON error shape.
  enum Code: String, Hashable, Sendable {
    case usage
    case notFound
    case ambiguous
    case alreadyExists
    case authenticationRejected
    case credentialsMissing
    case network
    case certificate
    case unsupported
    case server
    case platformUnsupported
    case credentialStore
    case store
    case outOfSpace
    case busy
    case interrupted
    case failed
  }

  var code: Code
  /// What people read; values from outside in it are sanitised when it is shown, and kept
  /// exact in JSON (``HumanText/raw``).
  var message: HumanText
  var exitStatus: Int32

  init(_ code: Code, _ message: HumanText, exitStatus: Int32? = nil) {
    self.code = code
    self.message = message
    self.exitStatus = exitStatus ?? Self.defaultStatus(code)
  }

  static func usage(_ message: HumanText) -> CLIError {
    CLIError(.usage, message)
  }

  private static func defaultStatus(_ code: Code) -> Int32 {
    switch code {
    case .usage: ExitStatus.usage
    case .authenticationRejected, .credentialsMissing, .certificate, .unsupported,
      .credentialStore:
      ExitStatus.needsAttention
    case .interrupted: ExitStatus.interrupted
    case .notFound, .ambiguous, .alreadyExists, .network, .server, .platformUnsupported, .store,
      .outOfSpace, .busy, .failed:
      ExitStatus.failure
    }
  }

  /// The error code and exit status for a provider's failure kind.
  static func code(for kind: MailProviderError.Kind) -> Code {
    switch kind {
    case .authenticationRejected: .authenticationRejected
    case .credentialsMissing: .credentialsMissing
    case .transient: .network
    case .secureConnectionFailed: .certificate
    case .unsupported: .unsupported
    case .cancelled: .interrupted
    case .mailboxReset, .mailboxNotFound, .messageNotFound, .messageTooLarge, .invalidRequest,
      .permanent:
      .server
    }
  }

  /// A provider's failure explained, for an account reached at `server` ("host:port").
  static func provider(_ error: MailProviderError, server: String, hint: String? = nil)
    -> CLIError
  {
    let code = code(for: error.kind)
    var message: HumanText
    switch code {
    case .authenticationRejected:
      message = "Sign-in to \(server) failed: the server rejected the user name or password."
    case .credentialsMissing:
      message =
        "No password is stored for this account. Set one with `\(AppIdentity.name) account "
        + "set-password`."
    case .network:
      message =
        "Could not reach \(server): \(error.detail). Check the host name, the port and the "
        + "network connection."
    case .certificate:
      message =
        "A secure connection to \(server) could not be established: the server's certificate is "
        + "not trusted or names another server (\(error.detail))."
    case .unsupported:
      message = "\(server) does not support what is needed: \(error.detail)."
    case .interrupted:
      message = "Interrupted."
    default:
      message = "\(server) refused the request: \(error.detail)."
    }
    if let hint, code == .authenticationRejected { message = "\(message) \(hint)" }
    return CLIError(code, message)
  }

  /// A failure of the credential store `storeName` ("the Keychain") while reading the secret
  /// of the account with address `account`.
  static func credentialStore(_ error: CredentialStoreError, storeName: String, account: String)
    -> CLIError
  {
    CLIError(
      .credentialStore,
      "Could not read the password of \(account) from \(storeName): \(error). "
        + CredentialStores.accessHint)
  }

  /// Any error, explained.
  static func from(_ error: any Error) -> CLIError {
    switch error {
    case let error as CLIError:
      return error
    case let error as MailProviderError:
      return provider(error, server: "the server")
    case let error as CredentialStoreError:
      return CLIError(
        .credentialStore,
        "Could not use \(CredentialStores.displayName): \(error). \(CredentialStores.accessHint)")
    case let error as MailStoreError:
      return CLIError(.store, "The local store failed: \(error).")
    case is CancellationError:
      return CLIError(.interrupted, "Interrupted.")
    default:
      return CLIError(.failed, "\(error)")
    }
  }
}

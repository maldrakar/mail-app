import MailCredentials
import MailProvider
import MailStore
import MailSync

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
    /// `delete` in an account without a Trash (0020).
    case noTrash
    /// `delete` of a message already in the Trash, without `--for-good`.
    case confirmationNeeded
    /// A message to send has no recipient (a reply to a sender that cannot be written as an
    /// address, without `--to`).
    case noRecipients
    /// A message larger than the account's outgoing server accepts, or refused as too large.
    case tooLarge
    /// The server refused a recipient for good; the message came back as a draft.
    case recipientRefused
    /// `account remove` of an account with unsent mail, without `--discard-unsent`.
    case unsentMail
    /// An outbox action the message's state does not allow (sending again a message that is
    /// being sent, say).
    case notAllowed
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
    case .usage, .noRecipients: ExitStatus.usage
    case .authenticationRejected, .credentialsMissing, .certificate, .unsupported,
      .credentialStore:
      ExitStatus.needsAttention
    case .interrupted: ExitStatus.interrupted
    case .notFound, .ambiguous, .alreadyExists, .network, .server, .platformUnsupported, .store,
      .outOfSpace, .busy, .failed, .noTrash, .confirmationNeeded, .tooLarge, .recipientRefused,
      .unsentMail, .notAllowed:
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
    case .network where error.reportedByServer:
      // The server answered: the connection works, so no advice about it. The detail says
      // what the server reported ("the server reported an error: ...", or "... and ended the
      // session (BYE): ...").
      message =
        "\(server) was reached, but \(error.detail). This is usually temporary; try again "
        + "later."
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

  /// An issue the sync engine describes itself (``MailSync/SyncIssue/reason``) explained, for an
  /// account reached at `server`; `nil` when the provider's error says it all. The server was
  /// reached in each case, so none is worded as a network problem. The code stays `network`,
  /// the code of every failure that may pass (docs/cli.md).
  static func described(_ issue: SyncIssue, server: String) -> CLIError? {
    switch issue.reason {
    case .unreadableHeaders(let path, let count)?:
      return CLIError(
        .network,
        "Some message headers in \(path) on \(server) are too large or unreadable (\(count) "
          + "met in one fetch of headers, each ending the connection); what arrived is "
          + "stored, and the next sync goes on with the rest.")
    case .listingWithoutInbox(let listed)?:
      let what: HumanText =
        switch listed {
        case 0: "\(server) listed no mailboxes"
        case 1: "\(server) listed 1 mailbox but no inbox"
        default: "\(server) listed \(listed) mailboxes but no inbox"
        }
      return CLIError(
        .network,
        "\(what); nothing was changed locally, and the next sync asks again (a server can do "
          + "this for a while, during maintenance for example).")
    case .reportedByServer?, nil:
      return nil
    }
  }

  /// A failure of the local store that the sync engine reported as an account's or a pass's
  /// issue (``MailSync/SyncIssue/localFailure``): never worded as a network problem.
  static func local(_ failure: SyncIssue.LocalFailure, detail: String) -> CLIError {
    let prefix = "the local store failed: "
    let what = detail.hasPrefix(prefix) ? String(detail.dropFirst(prefix.count)) : detail
    switch failure {
    case .busy:
      return storeBusy("The local store could not be written")
    case .outOfSpace:
      return CLIError(
        .outOfSpace,
        "The local store cannot be written: the disk is full (\(what)). Free some space and "
          + "try again.")
    case .failed:
      return CLIError(.store, "The local store failed: \(what).")
    }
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
    case let error where MailDatabase.isBusy(error):
      return storeBusy("The local store could not be used")
    case let error where MailDatabase.isStoreFailure(error):
      return CLIError(.store, "The local store failed: \(error).")
    default:
      return CLIError(.failed, "\(error)")
    }
  }
}

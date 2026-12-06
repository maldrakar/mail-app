import MailCredentials
import MailModel
import MailProvider
import MailSMTP
import MailTransport

/// How ``IMAPProvider`` reaches the outgoing server: `MailSMTP`'s client, or a stand-in in
/// tests (an `SMTPSendReport` cannot be made outside `MailSMTP`, so the seam passes its parts).
struct OutgoingTransport: Sendable {
  /// Sends a message, awaiting the closure before the end of data; returns the outcome and what
  /// the server offered, if learned.
  var send:
    @Sendable (
      SMTPConfiguration, SMTPMessage, SMTPEnvelope, SMTPCredentials,
      @Sendable () async throws -> Void
    ) async -> (SMTPSendOutcome, SMTPServerInfo?)
  /// Checks the server without sending.
  var check:
    @Sendable (SMTPConfiguration, SMTPCredentials) async -> Result<SMTPServerInfo, SMTPFailure>

  /// `MailSMTP`'s client.
  static let smtp = OutgoingTransport(
    send: { configuration, message, envelope, credentials, beforeEndOfData in
      let report = await SMTPClient(configuration: configuration).send(
        message, envelope: envelope, credentials: credentials, beforeEndOfData: beforeEndOfData)
      return (report.outcome, report.server)
    },
    check: { configuration, credentials in
      do throws(SMTPFailure) {
        return .success(
          try await SMTPClient(configuration: configuration).check(credentials: credentials))
      } catch {
        return .failure(error)
      }
    })
}

/// What a submission or a check needs before connecting: the configuration, the credential,
/// and the forms of the secret to remove from what is reported.
struct PreparedOutgoing: Sendable {
  var configuration: SMTPConfiguration
  var credentials: SMTPCredentials
  var secrets: [String]
}

/// The mapping from `MailSMTP`'s terms to the provider interface's (``MailProvider/OutgoingFailure``).
enum OutgoingMapping {
  /// The SMTP configuration for an account's outgoing server.
  ///
  /// - Throws: ``MailProvider/OutgoingFailure/Reason/notConfigured`` when there is no usable
  ///   outgoing server: none, no host, a port out of range, or plaintext to a host that is not
  ///   this machine.
  static func configuration(_ server: ServerSettings?, options: IMAPProvider.Options)
    throws(OutgoingFailure) -> SMTPConfiguration
  {
    guard let server, !server.host.isEmpty else {
      throw OutgoingFailure(.notConfigured, detail: "the account has no outgoing server")
    }
    guard (1...65_535).contains(server.port) else {
      throw OutgoingFailure(
        .notConfigured, detail: "the outgoing server's port \(server.port) is out of range")
    }
    let tls = SMTPConfiguration.TLSOptions(
      trustRoots: options.trustRoots, serverName: options.outgoingTLSServerName)
    let security: SMTPConfiguration.Security
    switch server.security {
    case .tls: security = .tls(tls)
    case .startTLS: security = .startTLS(tls)
    case .none:
      guard HostAddress.isLoopback(server.host) else {
        throw OutgoingFailure(
          .notConfigured,
          detail: "the outgoing server \(server.host) is set to no encryption, which is allowed "
            + "only on this machine")
      }
      security = .plaintextLoopbackOnlyForTesting
    }
    return SMTPConfiguration(
      host: server.host, port: server.port, security: security,
      connectTimeout: options.connectTimeout)
  }

  /// The SMTP credential for `secret`.
  ///
  /// - Throws: ``MailProvider/OutgoingFailure/Reason/notConfigured`` for an OAuth token, which
  ///   the outgoing side cannot use yet.
  static func credentials(_ secret: AccountSecret, username: String) throws(OutgoingFailure)
    -> SMTPCredentials
  {
    switch secret {
    case .password(let password), .appPassword(let password):
      return .password(username: username, password: password)
    case .oauth:
      throw OutgoingFailure(
        .notConfigured,
        detail: "signing in to the outgoing server with an OAuth token is not supported yet")
    }
  }

  /// The failure for an error of the credential store: only a store that cannot be read right
  /// now but may be later waits (``MailProvider/OutgoingFailure/Reason/credentialUnavailable``);
  /// an item that cannot be read any more, a store that failed for good (retrying will not
  /// help) and any other error of the store need the user
  /// (``MailProvider/OutgoingFailure/Reason/credentialsMissing``), as on the incoming side. A
  /// cancelled read is the call's cancellation.
  static func credentialFailure(_ error: any Error) -> OutgoingFailure {
    switch error {
    case is CancellationError:
      OutgoingFailure(
        .noAnswer(.cancelled), detail: "cancelled while reading the outgoing credential")
    case CredentialStoreError.temporarilyUnavailable:
      OutgoingFailure(
        .credentialUnavailable, detail: "the outgoing credential: \(error)")
    default:
      OutgoingFailure(
        .credentialsMissing, detail: "the outgoing credential: \(error)")
    }
  }

  /// What the provider interface says for a send's outcome.
  static func outcome(_ outcome: SMTPSendOutcome, sizeLimit: Int?, removing secrets: [String])
    -> SubmissionOutcome
  {
    switch outcome {
    case .sent(let reply): .accepted(serverText: Redaction.remove(secrets, from: reply.text))
    case .notSent(let failure):
      .notSent(self.failure(failure, sizeLimit: sizeLimit, removing: secrets))
    case .mayHaveBeenAccepted(let failure):
      .mayHaveBeenAccepted(self.failure(failure, sizeLimit: sizeLimit, removing: secrets))
    }
  }

  /// What the provider interface says for an SMTP failure. `sizeLimit` is the server's
  /// announced limit, when known, for a refusal of the message's size.
  static func failure(_ failure: SMTPFailure, sizeLimit: Int?, removing secrets: [String])
    -> OutgoingFailure
  {
    let reason: OutgoingFailure.Reason
    switch failure.reason {
    case .refused(let reply):
      reason =
        isTooLarge(reply, at: failure.step)
        ? .tooLarge(limit: sizeLimit) : .refused(temporary: reply.isTemporaryFailure)
    case .authenticationRejected:
      reason = .authenticationRejected
    case .recipientRefused(let address, let reply, _):
      reason = .recipientRefused(address: address, temporary: reply.isTemporaryFailure)
    case .recipientLimit(let accepted, let limit, _):
      reason = .recipientLimit(accepted: accepted, limit: limit)
    case .messageTooLarge(_, let limit):
      reason = .tooLarge(limit: limit)
    case .notOffered(let needed):
      switch needed {
      case .startTLS: reason = .notOffered(.secureConnectionUpgrade)
      case .authentication(let offered): reason = .notOffered(.signInMethod(offered: offered))
      case .smtpUTF8: reason = .notOffered(.nonASCIIAddresses)
      case .eightBitMIME: reason = .notOffered(.eightBitContent)
      }
    case .noAnswer(let problem):
      switch problem {
      case .connectFailed: reason = .noAnswer(.connectFailed)
      case .tlsFailed: reason = .noAnswer(.secureConnectionFailed)
      case .timedOut: reason = .noAnswer(.timedOut)
      case .connectionClosed: reason = .noAnswer(.connectionLost)
      case .cancelled: reason = .noAnswer(.cancelled)
      }
    case .protocolViolation:
      reason = .noAnswer(.invalidAnswer)
    case .invalidRequest:
      reason = .invalidRequest
    case .stoppedByCaller:
      reason = .stoppedBeforeCommitting
    }
    return OutgoingFailure(
      reason, serverText: failure.reply.map { Redaction.remove(secrets, from: $0.text) },
      detail: Redaction.remove(secrets, from: "the outgoing server, at \(failure)"))
  }

  /// Whether a refusal for good is about the message's size: enhanced code x.3.4 (too big for
  /// the system) or x.2.3 (over the administrative limit), or a 552 without an enhanced code at
  /// MAIL (which declares the size) or the message (RFC 5321 4.5.3.1.10 gives 552 for "exceeded
  /// storage allocation").
  static func isTooLarge(_ reply: SMTPReply, at step: SMTPStep) -> Bool {
    guard reply.isPermanentFailure else { return false }
    if let code = reply.enhancedCode {
      return (code.subject == 3 && code.detail == 4) || (code.subject == 2 && code.detail == 3)
    }
    guard reply.code == 552 else { return false }
    switch step {
    case .mailFrom, .data, .messageContent, .endOfData: return true
    default: return false
    }
  }

  /// What the provider interface says the server offers.
  static func info(_ info: SMTPServerInfo) -> OutgoingServerInfo {
    OutgoingServerInfo(
      sizeLimit: info.sizeLimit, acceptsNonASCIIAddresses: info.supportsSMTPUTF8,
      accepts8BitContent: info.supports8BitMIME)
  }
}

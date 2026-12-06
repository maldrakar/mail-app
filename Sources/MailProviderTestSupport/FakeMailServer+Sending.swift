import Foundation
import MailModel
import MailProvider

// MARK: - Sending and adding messages

extension FakeMailServer {
  /// A message given to ``FakeMailProvider/submit(_:envelope:beforeCommitting:)``, with what
  /// the submission
  /// answered.
  public struct Submission: Hashable, Sendable {
    /// The envelope it was submitted with.
    public var envelope: SubmissionEnvelope
    /// The file's bytes, read when it was submitted; `nil` when the file could not be read.
    public var content: Data?
    /// What the submission answered.
    public var outcome: SubmissionOutcome
  }

  /// What a submission answers when nothing is scripted.
  public static let defaultAcceptance = SubmissionOutcome.accepted(
    serverText: "2.0.0 Ok: queued as FAKE")

  /// What ``FakeMailProvider/checkOutgoingServer()`` reports by default, and what each
  /// submission reports in ``MailProvider/SubmissionResult/server``.
  public static let defaultOutgoingInfo = OutgoingServerInfo(
    sizeLimit: 10 * 1024 * 1024, acceptsNonASCIIAddresses: true, accepts8BitContent: true)

  /// Makes the next submission answer `outcome` instead of accepting the message, with
  /// `server` as what the outgoing server offered (`nil`: the call did not get that far).
  /// Scripted outcomes are used once, in the order they were added. The submission is recorded
  /// in ``submissions`` with its outcome either way; whether a scripted
  /// ``MailProvider/SubmissionOutcome/mayHaveBeenAccepted(_:)`` reached anyone is for the test to
  /// decide.
  ///
  /// `handedOver` says whether the submission got as far as handing over the whole message, so
  /// that it calls its `beforeCommitting` moment (and a throw there replaces `outcome`). `nil`
  /// decides by the outcome: an acceptance, a may-have-been-accepted, and a not-sent
  /// ``MailProvider/OutgoingFailure/Reason/refused(temporary:)`` (a refusal at the final
  /// answer) do; every other not-sent outcome does not. Pass `false` for a refusal at an earlier
  /// step, `true` for any other failure at the final answer.
  ///
  /// The scripted events of ``Operation/submit`` (``hangNext(_:afterElements:skippingCalls:)``
  /// and ``performDuring(_:afterElements:skippingCalls:_:)``) apply before the outcome: a hung
  /// submission whose task is cancelled answers
  /// ``MailProvider/OutgoingFailure/NoAnswer/cancelled``, not sent.
  public func scriptSubmissionNext(
    _ outcome: SubmissionOutcome, server: OutgoingServerInfo? = FakeMailServer.defaultOutgoingInfo,
    handedOver: Bool? = nil
  ) {
    let scripted = ScriptedSubmission(
      outcome: outcome, server: server,
      handedOver: handedOver ?? Self.handsOver(outcome))
    state.withLock { $0.sending.submissionScript.append(scripted) }
  }

  /// Whether a scripted `outcome` hands over the whole message, by default.
  static func handsOver(_ outcome: SubmissionOutcome) -> Bool {
    switch outcome {
    case .accepted, .mayHaveBeenAccepted: true
    case .notSent(let failure):
      if case .refused = failure.reason { true } else { false }
    }
  }

  /// Makes the next ``FakeMailProvider/checkOutgoingServer()`` throw `failure`. Scripted
  /// failures are used once, in the order they were added.
  public func failOutgoingCheckNext(_ failure: OutgoingFailure) {
    state.withLock { $0.sending.checkScript.append(failure) }
  }

  /// Chooses what ``FakeMailProvider/filesSentMessagesItself`` says (`false` by default, as
  /// for a generic IMAP account).
  public func setFilesSentMessagesItself(_ files: Bool) {
    state.withLock { $0.sending.filesSentMessagesItself = files }
  }

  /// Chooses what the outgoing server offers, from now on.
  public func setOutgoingInfo(_ info: OutgoingServerInfo) {
    state.withLock { $0.sending.info = info }
  }

  /// Every submission so far, in order, accepted or not.
  public var submissions: [Submission] { state.withLock { $0.sending.submissions } }

  /// The submissions the server accepted, in order: the messages that were sent.
  public var acceptedSubmissions: [Submission] {
    submissions.filter { if case .accepted = $0.outcome { true } else { false } }
  }

  var filesSentMessagesItself: Bool { state.withLock { $0.sending.filesSentMessagesItself } }

  /// Answers a submission: the next scripted outcome, else acceptance (a file that cannot be
  /// read is refused as an invalid request), calling `beforeCommitting` when the outcome hands
  /// over the whole message (see ``FakeMailProvider/submit(_:envelope:beforeCommitting:)``).
  /// Records it.
  func submit(
    _ file: URL, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    let content = try? Data(contentsOf: file)
    let planned = state.withLock { state -> ScriptedSubmission in
      if !state.sending.submissionScript.isEmpty {
        return state.sending.submissionScript.removeFirst()
      }
      if content == nil || envelope.recipients.isEmpty {
        let failure = OutgoingFailure(
          .invalidRequest,
          detail: content == nil ? "the message file cannot be read" : "no recipient")
        return ScriptedSubmission(
          outcome: .notSent(failure), server: state.sending.info, handedOver: false)
      }
      return ScriptedSubmission(
        outcome: Self.defaultAcceptance, server: state.sending.info, handedOver: true)
    }
    var result = SubmissionResult(outcome: planned.outcome, server: planned.server)
    if planned.handedOver {
      do {
        try await beforeCommitting()
      } catch {
        result.outcome = .notSent(
          OutgoingFailure(
            .stoppedBeforeCommitting,
            detail: "the caller stopped the submission before its end: \(error)"))
      }
    }
    state.withLock { state in
      state.sending.submissions.append(
        Submission(envelope: envelope, content: content, outcome: result.outcome))
    }
    return result
  }

  /// Answers a check: the next scripted failure, else what the server offers.
  func checkOutgoing() throws(OutgoingFailure) -> OutgoingServerInfo {
    let answer = state.withLock { state -> Result<OutgoingServerInfo, OutgoingFailure> in
      if state.sending.checkScript.isEmpty { return .success(state.sending.info) }
      return .failure(state.sending.checkScript.removeFirst())
    }
    return try answer.get()
  }

  /// Adds the message in `file` to the mailbox at `path` with `flags`, received at `date` (or a
  /// fixed date), and says where, as an IMAP server with UIDPLUS does: the new UID, unless the
  /// server is set not to report new UIDs or its write support says it has no UIDPLUS (see
  /// ``setWriteSupport(_:)``).
  func appendMessage(
    from file: URL, to path: String, flags: MessageFlags, date: Date?, support: WriteSupport
  ) throws -> NewUID {
    guard let content = try? Data(contentsOf: file), !content.isEmpty else {
      throw MailProviderError(
        .invalidRequest, "the message file is empty or cannot be read", sessionEnded: false)
    }
    let path = Self.normalized(path)
    return try state.withLock { state in
      guard var mailbox = state.mailboxes[path] else {
        throw MailProviderError(
          .mailboxNotFound, "no mailbox \(path)", mailbox: path, sessionEnded: false)
      }
      guard mailbox.info.isSelectable else {
        throw MailProviderError(
          .permanent, "the mailbox \(path) cannot hold messages", sessionEnded: false)
      }
      let uid = mailbox.nextUID
      mailbox.nextUID += 1
      let header = MessageHeader(
        uid: uid, messageIDHeader: Self.headerField("Message-ID", in: content),
        subject: Self.headerField("Subject", in: content),
        receivedDate: date ?? Date(timeIntervalSince1970: 1_780_000_000),
        size: Int64(content.count), flags: flags)
      let modSequence = mailbox.bump()
      mailbox.messages[uid] = StoredMessage(
        header: header, body: content, modSequence: modSequence)
      state.mailboxes[path] = mailbox
      guard state.reportsNewUIDs, support.removesChosenMessages else { return .notReported }
      return .reported(validity: MailboxValidity(uidValidity: mailbox.validity), uid: uid)
    }
  }

  /// The first line of the header field `name` in a message's header section, if present.
  static func headerField(_ name: String, in content: Data) -> String? {
    let text = String(decoding: content.prefix(64 * 1024), as: UTF8.self)
    let prefix = name.lowercased() + ":"
    for line in text.split(separator: "\r\n", omittingEmptySubsequences: false) {
      if line.isEmpty { return nil }
      if line.lowercased().hasPrefix(prefix) {
        return line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
      }
    }
    return nil
  }
}

/// The fake server's outgoing side.
struct SendingState: Sendable {
  var submissionScript: [ScriptedSubmission] = []
  var checkScript: [OutgoingFailure] = []
  var submissions: [FakeMailServer.Submission] = []
  var filesSentMessagesItself = false
  var info = FakeMailServer.defaultOutgoingInfo
}

/// A scripted answer to a submission.
struct ScriptedSubmission: Sendable {
  var outcome: SubmissionOutcome
  var server: OutgoingServerInfo?
  /// Whether the submission hands over the whole message, calling its `beforeCommitting`.
  var handedOver: Bool
}

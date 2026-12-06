import Foundation
import MailTransport
import NIOCore

/// An SMTP submission client (0025): the only code in the project that speaks SMTP.
///
/// Each call opens its own connection and ends it before it returns; nothing is kept between
/// calls, so one client value can be used from several tasks at once.
///
/// A send goes through these steps (``SMTPStep``), one command at a time (no pipelining, no
/// CHUNKING):
///
/// 1. connect (TCP, and TLS for implicit TLS), then the greeting (220);
/// 2. `EHLO [127.0.0.1]`;
/// 3. with STARTTLS: STARTTLS (220), the handshake, and EHLO again, the earlier capabilities
///    thrown away;
/// 4. AUTH PLAIN, else AUTH LOGIN, as the server offers after TLS;
/// 5. preparation: the message checked against SIZE, SMTPUTF8 and 8BITMIME, nothing sent;
/// 6. `MAIL FROM:<sender>` with `SIZE=`, `BODY=8BITMIME` and `SMTPUTF8` as needed;
/// 7. `RCPT TO:<address>` per recipient, stopping at the first refusal;
/// 8. DATA (354), the message streamed from its file, the caller's `beforeEndOfData` moment,
///    and the terminator with its reply;
/// 9. QUIT, waited for at most ``SMTPConfiguration/quitTimeout``.
///
/// After a refusal by the server, or by the client itself at preparation or for a missing
/// extension, the session ends with QUIT; after anything else (no answer, a protocol violation)
/// the connection is closed. With STARTTLS required, nothing but EHLO and STARTTLS is ever sent
/// before TLS is up.
///
/// Cancellation: cancelling the calling task closes the connection at once, at any step, and the
/// call returns the step's classification with ``SMTPConnectionProblem/cancelled``, like a lost
/// connection at that step.
public struct SMTPClient: Sendable {
  /// The server and the limits.
  public let configuration: SMTPConfiguration
  let clock: TimeoutClock
  let probe: SMTPProbe?
  /// How many bytes of the file are read and sent at a time.
  let chunkSize: Int

  /// A client for the server in `configuration`.
  public init(configuration: SMTPConfiguration) {
    self.init(configuration: configuration, clock: .system)
  }

  /// A client timing out on `clock`, observed through `probe`, reading `chunkSize` bytes at a
  /// time (tests pass their own).
  init(
    configuration: SMTPConfiguration, clock: TimeoutClock, probe: SMTPProbe? = nil,
    chunkSize: Int = 64 * 1024
  ) {
    self.configuration = configuration
    self.clock = clock
    self.probe = probe
    self.chunkSize = max(chunkSize, 1)
  }

  // MARK: Check

  /// Checks the outgoing server without sending anything: connects, negotiates TLS,
  /// authenticates with `credentials` (none: no AUTH), and quits.
  ///
  /// - Returns: what the server offers after TLS.
  /// - Throws: the failure, classified as for a send.
  public func check(credentials: SMTPCredentials?) async throws(SMTPFailure) -> SMTPServerInfo {
    let session = try await SMTPSession.open(
      configuration, credentials: credentials, clock: clock, probe: probe)
    let info = session.capabilities.info
    await session.quit()
    return info
  }

  // MARK: Send

  /// Sends `message` to `envelope`'s recipients, signing in with `credentials` (none: no AUTH).
  ///
  /// `beforeEndOfData` is the caller's last chance to act while the message is provably unsent,
  /// for example to save that the end of data is about to be written (0026). The client awaits
  /// it exactly once per send, after the whole message content has been handed to the channel
  /// (all but the line end that the terminator carries) and before the terminator CRLF "." CRLF
  /// is written; it is not called when the send failed before that point, also when the failure
  /// had happened but was only recorded by the connection. Everything that happens before it
  /// returns ends in ``SMTPSendOutcome/notSent(_:)``; from the moment it returns, the boundary
  /// of ``SMTPSendOutcome`` applies and a failure may be
  /// ``SMTPSendOutcome/mayHaveBeenAccepted(_:)``. When it throws, the terminator is not
  /// written, the connection is closed (no QUIT: the server is reading message content), and the
  /// outcome is ``SMTPSendOutcome/notSent(_:)`` with ``SMTPFailure/Reason/stoppedByCaller(_:)``
  /// at ``SMTPStep/messageContent``.
  ///
  /// No timeout of the client runs while `beforeEndOfData` is awaited (no reply is awaited and
  /// the message's chunks were all taken): the caller bounds its own work. The server may drop
  /// the idle connection meanwhile; that is a failure before the end of data, found when the
  /// client goes on, and ``SMTPSendOutcome/notSent(_:)``. Cancelling the task while it is
  /// awaited is seen when it returns: ``SMTPSendOutcome/notSent(_:)`` with
  /// ``SMTPConnectionProblem/cancelled``.
  ///
  /// Never throws: every outcome, cancellation included, is a value (see ``SMTPSendOutcome`` for
  /// the exact boundary of "may have been accepted").
  public func send(
    _ message: SMTPMessage, envelope: SMTPEnvelope, credentials: SMTPCredentials?,
    beforeEndOfData: @Sendable () async throws -> Void = {}
  ) async -> SMTPSendReport {
    var info: SMTPServerInfo?
    let outcome = await send(
      message, envelope: envelope, credentials: credentials, beforeEndOfData: beforeEndOfData,
      info: &info)
    return SMTPSendReport(outcome: outcome, server: info)
  }

  private func send(
    _ message: SMTPMessage, envelope: SMTPEnvelope, credentials: SMTPCredentials?,
    beforeEndOfData: @Sendable () async throws -> Void, info: inout SMTPServerInfo?
  ) async -> SMTPSendOutcome {
    if let problem = Self.problem(message, envelope) {
      return .notSent(SMTPFailure(step: .connect, reason: .invalidRequest(problem)))
    }
    let file: FileHandle
    do {
      file = try FileHandle(forReadingFrom: message.file)
    } catch {
      return .notSent(
        SMTPFailure(
          step: .connect,
          reason: .invalidRequest("the message file cannot be opened: \(error)")))
    }
    defer { try? file.close() }

    let session: SMTPSession
    do {
      session = try await SMTPSession.open(
        configuration, credentials: credentials, clock: clock, probe: probe)
    } catch {
      return .notSent(error)
    }
    let capabilities = session.capabilities
    info = capabilities.info
    do {
      let reply = try await transaction(
        message, envelope, file: file, session: session, beforeEndOfData: beforeEndOfData)
      await session.quit()
      return .sent(reply)
    } catch {
      switch error {
      case .notSent(let failure):
        await session.end(after: failure)
        return .notSent(failure)
      case .mayHaveBeenAccepted(let failure):
        session.close()
        return .mayHaveBeenAccepted(failure)
      }
    }
  }

  /// How a transaction ends when it does not end in acceptance.
  private enum TransactionEnd: Error {
    case notSent(SMTPFailure)
    case mayHaveBeenAccepted(SMTPFailure)
  }

  /// Preparation, MAIL, RCPT, DATA and the message; returns the reply to the end of data.
  private func transaction(
    _ message: SMTPMessage, _ envelope: SMTPEnvelope, file: FileHandle, session: SMTPSession,
    beforeEndOfData: @Sendable () async throws -> Void
  ) async throws(TransactionEnd) -> SMTPReply {
    let capabilities = session.capabilities
    let server = capabilities.info
    if let limit = server.sizeLimit, message.byteCount > limit {
      throw .notSent(
        SMTPFailure(
          step: .preparation, reason: .messageTooLarge(size: message.byteCount, limit: limit)))
    }
    let addresses = [envelope.sender] + envelope.recipients
    let utf8 = message.needsSMTPUTF8 || addresses.contains { !$0.utf8.allSatisfy { $0 < 128 } }
    if utf8, !server.supportsSMTPUTF8 {
      throw .notSent(SMTPFailure(step: .preparation, reason: .notOffered(.smtpUTF8)))
    }
    if !utf8, message.contains8BitBytes, !server.supports8BitMIME {
      throw .notSent(SMTPFailure(step: .preparation, reason: .notOffered(.eightBitMIME)))
    }
    var parameters: [String] = []
    if capabilities.offers("SIZE") { parameters.append("SIZE=\(message.byteCount)") }
    if utf8 || message.contains8BitBytes, server.supports8BitMIME {
      parameters.append("BODY=8BITMIME")
    }
    if utf8 { parameters.append("SMTPUTF8") }

    do {
      let mail = try await session.command(
        (["MAIL FROM:<\(envelope.sender)>"] + parameters).joined(separator: " "), at: .mailFrom)
      try session.expect(mail, code: 250, at: .mailFrom)
      for (index, address) in envelope.recipients.enumerated() {
        let reply = try await session.command("RCPT TO:<\(address)>", at: .recipient)
        try Self.checkRecipient(reply, address: address, accepted: index)
      }
      let data = try await session.command("DATA", at: .data)
      try session.expect(data, exactly: 354, at: .data)
    } catch {
      throw .notSent(error)
    }
    return try await stream(file, session: session, beforeEndOfData: beforeEndOfData)
  }

  /// Classifies the reply to RCPT for the recipient after `accepted` accepted ones.
  static func checkRecipient(_ reply: SMTPReply, address: String, accepted: Int)
    throws(SMTPFailure)
  {
    if reply.isSuccess { return }
    guard reply.isTemporaryFailure || reply.isPermanentFailure else {
      throw SMTPFailure(
        step: .recipient,
        reason: .protocolViolation("expected a 2xx reply to RCPT, got \(reply.code)"))
    }
    // The limit: an enhanced x.5.3 with any 4xx or 5xx code, or a 552 without an enhanced code
    // (RFC 5321 4.5.3.1.10). A 552 whose enhanced code says something else (5.2.2, mailbox
    // full) refuses that recipient.
    let tooMany: Bool
    if let enhanced = reply.enhancedCode {
      tooMany = enhanced.subject == 5 && enhanced.detail == 3
    } else {
      tooMany = reply.code == 552
    }
    if tooMany, accepted > 0 {
      throw SMTPFailure(
        step: .recipient,
        reason: .recipientLimit(accepted: accepted, limit: Self.limit(in: reply), reply: reply))
    }
    throw SMTPFailure(
      step: .recipient,
      reason: .recipientRefused(address: address, reply: reply, acceptedBefore: accepted))
  }

  /// The first number in the reply's text after the enhanced code, if any.
  static func limit(in reply: SMTPReply) -> Int? {
    var text = Substring(reply.lines.joined(separator: " "))
    if let code = reply.enhancedCode, text.hasPrefix(code.description) {
      text = text.dropFirst(code.description.count)
    }
    guard let start = text.firstIndex(where: \.isWholeNumber) else { return nil }
    return Int(text[start...].prefix(while: \.isWholeNumber).prefix(9))
  }

  /// Streams the file as DATA content, awaits `beforeEndOfData`, and returns the reply to the
  /// terminator.
  private func stream(
    _ file: FileHandle, session: SMTPSession,
    beforeEndOfData: @Sendable () async throws -> Void
  ) async throws(TransactionEnd) -> SMTPReply {
    let control = session.control
    let allocator = ByteBufferAllocator()
    var stuffer = DotStuffer()
    while true {
      if Task.isCancelled {
        throw .notSent(SMTPFailure(step: .messageContent, reason: .noAnswer(.cancelled)))
      }
      let chunk: Data
      do {
        chunk = try file.read(upToCount: chunkSize) ?? Data()
      } catch {
        throw .notSent(
          SMTPFailure(
            step: .messageContent,
            reason: .invalidRequest("the message file cannot be read: \(error)")))
      }
      if chunk.isEmpty { break }
      var out = allocator.buffer(capacity: chunk.count + chunk.count / 16 + 8)
      chunk.withUnsafeBytes { stuffer.process($0, into: &out) }
      if out.readableBytes == 0 { continue }
      let watch = TimeoutWatcher.Watch(
        deadline: clock.deadline(after: configuration.dataBlockTimeout),
        error: SMTPChannelError.timedOut)
      do {
        try await session.wait(control.writeData(out, watch: watch))
      } catch {
        throw .notSent(session.failure(error, at: .messageContent))
      }
    }
    var terminator = allocator.buffer(capacity: 5)
    stuffer.finish(into: &terminator)
    if Task.isCancelled {
      throw .notSent(SMTPFailure(step: .messageContent, reason: .noAnswer(.cancelled)))
    }
    // The caller's moment comes only while the session has not failed: a failure the connection
    // recorded (a reply during the data, the connection lost) ends the send here, not sent.
    do {
      try await session.wait(control.ready())
    } catch {
      throw .notSent(session.failure(error, at: .messageContent))
    }
    do {
      try await beforeEndOfData()
    } catch {
      throw .notSent(
        SMTPFailure(step: .messageContent, reason: .stoppedByCaller(String(describing: error))))
    }
    // Everything up to here is not sent: a cancellation or a failure recorded while the caller's
    // moment ran included (the handler then writes nothing and reports Unsent).
    if Task.isCancelled {
      throw .notSent(SMTPFailure(step: .messageContent, reason: .noAnswer(.cancelled)))
    }
    // "May have been accepted" begins inside this request: the handler writes the terminator
    // (all of it, in one write) unless the connection had already failed, which it reports as
    // Unsent. Any other failure from here on, and any reply that is not 4xx or 5xx, may follow
    // a terminator the server received (SMTPSendOutcome).
    let reply: SMTPReply
    do {
      reply = try await session.wait(
        control.request(
          terminator,
          watch: .init(
            inactivityTimeout: TimeAmount(configuration.finalReplyTimeout),
            error: SMTPChannelError.timedOut)))
    } catch let error as SMTPChannelHandler.Unsent {
      throw .notSent(session.failure(error.error, at: .messageContent))
    } catch {
      throw .mayHaveBeenAccepted(session.failure(error, at: .endOfData))
    }
    if reply.isSuccess { return reply }
    if reply.isTemporaryFailure || reply.isPermanentFailure {
      throw .notSent(SMTPFailure(step: .endOfData, reason: .refused(reply)))
    }
    throw .mayHaveBeenAccepted(
      SMTPFailure(
        step: .endOfData,
        reason: .protocolViolation("expected a 2xx reply to the end of data, got \(reply.code)")))
  }

  // MARK: Validation

  /// What is wrong with the request, or `nil`.
  static func problem(_ message: SMTPMessage, _ envelope: SMTPEnvelope) -> String? {
    guard !envelope.recipients.isEmpty else { return "the envelope has no recipient" }
    guard message.byteCount >= 0 else { return "the message size is negative" }
    for address in [envelope.sender] + envelope.recipients {
      if address.unicodeScalars.contains(where: {
        $0.value < 0x20 || $0.value == 0x7F || $0 == "<" || $0 == ">"
      }) {
        return "the address \(address.debugDescription) holds a control character or an angle "
          + "bracket"
      }
    }
    if envelope.recipients.contains(where: \.isEmpty) { return "a recipient address is empty" }
    return nil
  }
}

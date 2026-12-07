import MailTransport
import NIOCore
import NIOSSL
import Synchronization

/// One connection to an SMTP server, driven by one task from start to end (it is not shared, so
/// it needs no actor). Every wait goes through ``wait(_:)``: cancelling the task closes the
/// channel, which ends the wait at once.
final class SMTPSession {
  let control: SMTPChannelControl
  let configuration: SMTPConfiguration
  let clock: TimeoutClock
  /// What the last EHLO announced.
  private(set) var capabilities = SMTPCapabilities(ehlo: SMTPReply(code: 250, lines: []))
  /// Whether a QUIT may be sent: not in clear while STARTTLS is required and TLS is not up.
  private(set) var mayQuit: Bool

  private init(control: SMTPChannelControl, configuration: SMTPConfiguration, clock: TimeoutClock) {
    self.control = control
    self.configuration = configuration
    self.clock = clock
    if case .startTLS = configuration.security { mayQuit = false } else { mayQuit = true }
  }

  // MARK: Opening

  /// Connects, reads the greeting, says EHLO, upgrades with STARTTLS when configured (EHLO again
  /// after it) and authenticates. On failure the connection is ended (see ``end(after:)``).
  static func open(
    _ configuration: SMTPConfiguration, credentials: SMTPCredentials?, clock: TimeoutClock,
    probe: SMTPProbe?
  ) async throws(SMTPFailure) -> SMTPSession {
    if let problem = configuration.problem() {
      throw SMTPFailure(step: .connect, reason: .invalidRequest(problem))
    }
    // Built before connecting, so a bad TLS configuration fails before anything goes out.
    var setup: TLSClientSetup?
    if let options = configuration.tlsOptions {
      do {
        setup = try TLSClientSetup(options: options, host: configuration.host)
      } catch {
        throw SMTPFailure(step: .connect, reason: .invalidRequest(error.detail))
      }
    }
    if Task.isCancelled { throw SMTPFailure(step: .connect, reason: .noAnswer(.cancelled)) }
    var implicit: TLSClientSetup?
    if case .tls = configuration.security { implicit = setup }
    let control: SMTPChannelControl
    do {
      control = try await openCancellably(configuration, tls: implicit, clock: clock, probe: probe)
    } catch {
      throw SMTPFailure(step: .connect, reason: connectReason(error))
    }
    let session = SMTPSession(control: control, configuration: configuration, clock: clock)
    do {
      try await session.start(setup: setup, credentials: credentials)
    } catch {
      await session.end(after: error)
      throw error
    }
    return session
  }

  private func start(setup: TLSClientSetup?, credentials: SMTPCredentials?)
    async throws(SMTPFailure)
  {
    let greeting: SMTPReply
    do {
      greeting = try await wait(control.greeting)
    } catch {
      var found = failure(error, at: .greeting)
      // Implicit TLS is set up while the greeting is awaited; a failed handshake is the connect.
      if case .noAnswer(.tlsFailed) = found.reason { found.step = .connect }
      throw found
    }
    try expect(greeting, exactly: 220, at: .greeting)
    try await ehlo()
    if case .startTLS = configuration.security, let setup {
      guard capabilities.startTLS else {
        throw SMTPFailure(step: .startTLS, reason: .notOffered(.startTLS))
      }
      let upgrade = SMTPChannelHandler.Upgrade(
        setup: setup,
        watch: .init(
          deadline: clock.deadline(after: configuration.connectTimeout),
          error: SMTPChannelError.timedOut))
      let reply = try await command("STARTTLS", at: .startTLS, upgrade: upgrade)
      try expect(reply, exactly: 220, at: .startTLS)
      do {
        try await wait(control.handshake())
      } catch {
        throw failure(error, at: .startTLS)
      }
      mayQuit = true
      // RFC 3207 4.2: what the server said before TLS is forgotten.
      capabilities = SMTPCapabilities(ehlo: SMTPReply(code: 250, lines: []))
      try await ehlo()
    }
    if let credentials { try await authenticate(credentials) }
  }

  private func ehlo() async throws(SMTPFailure) {
    // 0025: an address literal, never the machine's name or address.
    let reply = try await command("EHLO [127.0.0.1]", at: .ehlo)
    try expect(reply, code: 250, at: .ehlo)
    capabilities = SMTPCapabilities(ehlo: reply)
  }

  // MARK: Authentication

  private func authenticate(_ credentials: SMTPCredentials) async throws(SMTPFailure) {
    let offered = capabilities.authMechanisms
    let notOffered = SMTPFailure(
      step: .authentication, reason: .notOffered(.authentication(offered: offered.sorted())))
    switch credentials.secret {
    case .password(let username, let password):
      if offered.contains("PLAIN") {
        let reply = try await command(
          "AUTH PLAIN " + SASL.plain(username: username, password: password),
          at: .authentication)
        try finishAuthentication(reply)
      } else if offered.contains("LOGIN") {
        var reply = try await command("AUTH LOGIN", at: .authentication)
        for value in [username, password] {
          guard reply.code == 334 else { break }
          reply = try await command(SASL.login(value), at: .authentication)
        }
        try finishAuthentication(reply)
      } else {
        throw notOffered
      }
    case .oauth2(let username, let accessToken):
      guard offered.contains("XOAUTH2") else { throw notOffered }
      var reply = try await command(
        "AUTH XOAUTH2 " + SASL.xoauth2(username: username, accessToken: accessToken),
        at: .authentication)
      if reply.code == 334 {
        // The challenge holds the error's details (base64 JSON); an empty line ends the exchange
        // and the server sends its final refusal.
        reply = try await command("", at: .authentication)
      }
      try finishAuthentication(reply)
    }
  }

  private func finishAuthentication(_ reply: SMTPReply) throws(SMTPFailure) {
    if reply.isSuccess { return }
    if reply.isPermanentFailure, Self.isCredentialRejection(reply) {
      throw SMTPFailure(step: .authentication, reason: .authenticationRejected(reply))
    }
    try expect(reply, code: 235, at: .authentication)
  }

  /// 535 and its kin: credentials invalid (535, 5.7.8) or the mechanism too weak (534, 5.7.9).
  static func isCredentialRejection(_ reply: SMTPReply) -> Bool {
    if reply.code == 535 || reply.code == 534 { return true }
    guard let code = reply.enhancedCode, code.statusClass == 5, code.subject == 7 else {
      return false
    }
    return code.detail == 8 || code.detail == 9
  }

  // MARK: Commands

  /// Sends `line` with CRLF and returns the reply, waiting at most the reply timeout (or
  /// `timeout`) of silence.
  func command(
    _ line: String, at step: SMTPStep, upgrade: SMTPChannelHandler.Upgrade? = nil
  ) async throws(SMTPFailure) -> SMTPReply {
    try await request(
      ByteBuffer(string: line + "\r\n"), at: step,
      watch: .init(
        inactivityTimeout: TimeAmount(configuration.replyTimeout),
        error: SMTPChannelError.timedOut),
      upgrade: upgrade)
  }

  /// Writes `bytes` and returns the reply under `watch`.
  func request(
    _ bytes: ByteBuffer, at step: SMTPStep, watch: TimeoutWatcher.Watch,
    upgrade: SMTPChannelHandler.Upgrade? = nil
  ) async throws(SMTPFailure) -> SMTPReply {
    if Task.isCancelled { throw SMTPFailure(step: step, reason: .noAnswer(.cancelled)) }
    do {
      return try await wait(control.request(bytes, watch: watch, upgrade: upgrade))
    } catch {
      throw failure(error, at: step)
    }
  }

  /// Throws unless `reply` has `code`'s class: a 4xx or 5xx reply is ``SMTPFailure/Reason/refused(_:)``,
  /// anything else a protocol violation.
  func expect(_ reply: SMTPReply, code: Int, at step: SMTPStep) throws(SMTPFailure) {
    if reply.code / 100 == code / 100 { return }
    try refuse(reply, expected: "a \(code / 100)xx reply", at: step)
  }

  /// Throws unless `reply` is exactly `code`, for the replies the protocol names (220 to greet
  /// and to STARTTLS, 354 to DATA): a 4xx or 5xx reply is ``SMTPFailure/Reason/refused(_:)``,
  /// anything else (also another code of the same class) a protocol violation.
  func expect(_ reply: SMTPReply, exactly code: Int, at step: SMTPStep) throws(SMTPFailure) {
    if reply.code == code { return }
    try refuse(reply, expected: "\(code)", at: step)
  }

  private func refuse(_ reply: SMTPReply, expected: String, at step: SMTPStep)
    throws(SMTPFailure)
  {
    if reply.isTemporaryFailure || reply.isPermanentFailure {
      throw SMTPFailure(step: step, reason: .refused(reply))
    }
    throw SMTPFailure(
      step: step, reason: .protocolViolation("expected \(expected), got \(reply.code)"))
  }

  /// Waits for `future`; cancelling the task closes the channel, which fails the future.
  func wait<Value: Sendable>(_ future: EventLoopFuture<Value>) async throws -> Value {
    let channel = control.channel
    return try await withTaskCancellationHandler {
      try await future.get()
    } onCancel: {
      channel.close(promise: nil)
    }
  }

  // MARK: Ending

  /// Ends the session after `failure`: with QUIT when the server answered (a refusal) or the
  /// client refused on its own and the connection is fine, else by closing it.
  func end(after failure: SMTPFailure) async {
    switch failure.reason {
    case .refused, .authenticationRejected, .recipientRefused, .recipientLimit,
      .messageTooLarge, .notOffered:
      await quit()
    case .noAnswer, .protocolViolation, .invalidRequest, .stoppedByCaller:
      close()
    }
  }

  /// Sends QUIT and waits for its reply at most ``SMTPConfiguration/quitTimeout`` (a deadline,
  /// so a server that never answers cannot hold the caller), then closes. Never fails. Sends
  /// nothing in clear while STARTTLS is required and TLS is not up.
  func quit() async {
    if mayQuit {
      let watch = TimeoutWatcher.Watch(
        deadline: clock.deadline(after: configuration.quitTimeout),
        error: SMTPChannelError.timedOut)
      _ = try? await request(ByteBuffer(string: "QUIT\r\n"), at: .endOfData, watch: watch)
    }
    close()
  }

  func close() {
    control.channel.close(promise: nil)
  }

  // MARK: Errors

  /// Classifies an error from the channel at `step`.
  func failure(_ error: any Error, at step: SMTPStep) -> SMTPFailure {
    SMTPFailure(step: step, reason: Self.reason(error))
  }

  static func reason(_ error: any Error) -> SMTPFailure.Reason {
    if Task.isCancelled || error is CancellationError { return .noAnswer(.cancelled) }
    switch error {
    case let error as SMTPFailure:
      return error.reason
    case let error as SMTPChannelHandler.Unsent:
      return reason(error.error)
    case let error as SMTPChannelError:
      switch error {
      case .timedOut: return .noAnswer(.timedOut)
      case .closed: return .noAnswer(.connectionClosed(nil))
      case .malformed(let detail): return .protocolViolation(detail)
      case .unsolicitedReply(let reply):
        return .protocolViolation("a reply the client did not wait for: \(reply)")
      case .busy: return .protocolViolation("two requests at once (a client bug)")
      case .noUpgrade: return .protocolViolation("no TLS handshake was started (a client bug)")
      }
    case let error as NIOSSLError:
      if case .uncleanShutdown = error {
        return .noAnswer(.connectionClosed(String(describing: error)))
      }
      return .noAnswer(.tlsFailed(String(describing: error)))
    case is NIOSSLExtraError, is BoringSSLError, is ServerNameVerifier.Mismatch:
      return .noAnswer(.tlsFailed(String(describing: error)))
    case let error as ChannelError:
      if case .connectTimeout = error { return .noAnswer(.timedOut) }
      return .noAnswer(.connectionClosed(String(describing: error)))
    default:
      return .noAnswer(.connectionClosed(String(describing: error)))
    }
  }

  /// Classifies an error of the TCP connect (with the TLS handshake for implicit TLS).
  static func connectReason(_ error: any Error) -> SMTPFailure.Reason {
    switch reason(error) {
    case .noAnswer(.connectionClosed(let detail)):
      .noAnswer(.connectFailed(detail ?? String(describing: error)))
    case let other: other
    }
  }

  // MARK: Connecting

  /// Connects and installs the pipeline, returning as soon as the calling task is cancelled.
  ///
  /// SwiftNIO's connect does not observe task cancellation, so it runs in a task of its own; a
  /// cancelled caller gets `CancellationError` at once and a channel that opens after that is
  /// closed.
  private static func openCancellably(
    _ configuration: SMTPConfiguration, tls: TLSClientSetup?, clock: TimeoutClock,
    probe: SMTPProbe?
  ) async throws -> SMTPChannelControl {
    let race = OpenRace()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard race.install(continuation) else { return }
        Task {
          do {
            let control = try await connect(configuration, tls: tls, clock: clock, probe: probe)
            if !race.finish(.success(control)) { control.channel.close(promise: nil) }
          } catch {
            race.finish(.failure(error))
          }
        }
      }
    } onCancel: {
      race.finish(.failure(CancellationError()))
    }
  }

  private static func connect(
    _ configuration: SMTPConfiguration, tls: TLSClientSetup?, clock: TimeoutClock,
    probe: SMTPProbe?
  ) async throws -> SMTPChannelControl {
    // One deadline over the TCP connect, the TLS handshake and the greeting.
    let deadline = clock.deadline(after: configuration.connectTimeout)
    let parser = ReplyParser(
      maximumLineLength: configuration.effectiveLineLength,
      maximumLines: configuration.effectiveLines)
    return try await PosixConnector().connect(
      host: configuration.host, port: configuration.port, tls: tls,
      connectTimeout: configuration.connectTimeout
    ) { channel in
      let statistics = SMTPStatistics()
      let tracker = ActivityTracker(statistics: TransportStatistics(), clock: clock)
      let handler = SMTPChannelHandler(
        eventLoop: channel.eventLoop, tracker: tracker,
        connectWatch: .init(deadline: deadline, error: SMTPChannelError.timedOut),
        clock: clock, parser: parser, statistics: statistics)
      try probe?.tune(channel)
      let operations = channel.pipeline.syncOperations
      try operations.addHandler(tracker)
      try operations.addHandler(handler)
      let control = SMTPChannelControl(
        channel: channel, handler: NIOLoopBound(handler, eventLoop: channel.eventLoop),
        greeting: handler.greeting, statistics: statistics)
      probe?.attach(control)
      return control
    }
  }

  /// Hands the result of an open to whichever comes first: the open, or the caller's
  /// cancellation.
  private final class OpenRace: Sendable {
    private enum Phase {
      case waiting
      case cancelledEarly
      case installed(CheckedContinuation<SMTPChannelControl, any Error>)
      case done
    }

    private let phase = Mutex(Phase.waiting)

    /// Stores the continuation; returns `false` (after resuming it) when the caller was already
    /// cancelled.
    func install(_ continuation: CheckedContinuation<SMTPChannelControl, any Error>) -> Bool {
      let cancelled = phase.withLock { phase in
        if case .cancelledEarly = phase {
          phase = .done
          return true
        }
        phase = .installed(continuation)
        return false
      }
      if cancelled { continuation.resume(throwing: CancellationError()) }
      return !cancelled
    }

    /// Resumes the caller with `result` unless it was already resumed; returns whether it was.
    @discardableResult
    func finish(_ result: Result<SMTPChannelControl, any Error>) -> Bool {
      let continuation = phase.withLock {
        phase -> CheckedContinuation<SMTPChannelControl, any Error>? in
        switch phase {
        case .installed(let continuation):
          phase = .done
          return continuation
        case .waiting:
          phase = .cancelledEarly
          return nil
        case .cancelledEarly, .done:
          return nil
        }
      }
      continuation?.resume(with: result)
      return continuation != nil
    }
  }
}

/// A window into a session for tests: the channel control once the pipeline is installed, and
/// socket settings that make back-pressure independent of the platform's buffer sizes.
final class SMTPProbe: Sendable {
  private let state = Mutex<SMTPChannelControl?>(nil)
  /// SO_SNDBUF for the client's socket; `nil` keeps the system's.
  let sendBufferSize: Int?
  /// The channel's write-buffer water marks; `nil` keeps SwiftNIO's.
  let writeBufferWaterMark: ChannelOptions.Types.WriteBufferWaterMark?

  init(
    sendBufferSize: Int? = nil,
    writeBufferWaterMark: ChannelOptions.Types.WriteBufferWaterMark? = nil
  ) {
    self.sendBufferSize = sendBufferSize
    self.writeBufferWaterMark = writeBufferWaterMark
  }

  /// Applies the settings to the client's channel, before its handlers are added.
  func tune(_ channel: any Channel) throws {
    guard let options = channel.syncOptions else { return }
    if let sendBufferSize {
      try options.setOption(ChannelOptions.socketOption(.so_sndbuf), value: .init(sendBufferSize))
    }
    if let writeBufferWaterMark {
      try options.setOption(ChannelOptions.writeBufferWaterMark, value: writeBufferWaterMark)
    }
  }

  func attach(_ control: SMTPChannelControl) {
    state.withLock { $0 = control }
  }

  var control: SMTPChannelControl? { state.withLock { $0 } }

  /// Checks the running watch now (tests advance their clock, then call this).
  func checkTimeout() async {
    await control?.checkTimeout()
  }

  /// Whether the session has failed: a watch expired, the connection ended, a reply was
  /// malformed (`false` before the pipeline is installed).
  func hasFailed() async -> Bool {
    await control?.hasFailed() ?? false
  }

  /// The client's buffer high-water mark (see ``SMTPStatistics``).
  var maximumBufferedBytes: Int {
    control?.statistics.maximumBufferedBytes.load(ordering: .relaxed) ?? 0
  }
}

import Foundation
import MailModel
import MailTransport
import NIOCore
import NIOIMAP
import NIOSSL
import Synchronization

/// One connection to an IMAP server: the only code in the project that speaks IMAP.
///
/// ## Concurrency contract
/// - The connection is an actor, so it can be shared between tasks, but it runs **one command at
///   a time** (no pipelining). A call made while another command or a streamed result is still
///   running throws ``IMAPError/commandInProgress`` without sending anything. Open a second
///   connection to do two things at once.
/// - Streamed results (``fetchHeaders(uids:items:_:)``,
///   ``fetchChanges(since:uids:_:)``, ``fetchBody(uid:_:)``) are scoped: the
///   stream is valid only inside the closure, and the command occupies the connection until the
///   closure returns. If the closure returns or throws before the stream ended, the rest of the
///   response is not read and the connection is **closed**. A stream is read by one task at a
///   time: a second task asking for an element while another waits gets
///   ``IMAPError/streamReadConcurrently`` (nothing else changes).
/// - A call refused with ``IMAPError/commandInProgress`` (including ``logout()``) sends nothing
///   and changes no state. ``close()`` is the way to abort a running command.
/// - After a NO or BAD answer (``IMAPError/commandFailed(command:response:)``,
///   ``IMAPError/authenticationFailed(_:)``) the connection stays usable.
/// - After any other error — a timeout, a protocol violation, a dropped connection, an oversized
///   response — and after cancellation of a running command, the connection is **closed**; later
///   calls throw ``IMAPError/connectionUnavailable(reason:)``. Open a new connection.
/// - Cancellation: when the calling task is cancelled before a command is sent, the call throws
///   `CancellationError` and the connection is untouched. When it is cancelled while a command
///   waits for its response (including while a stream is being read), the call throws
///   `CancellationError` promptly and the connection is closed, because the server's answer
///   would otherwise be left half-read.
/// - Timeouts: ``IMAPConfiguration/connectTimeout`` is one deadline for the TCP connect, the TLS
///   handshake and the greeting; ``IMAPConfiguration/commandInactivityTimeout`` bounds the
///   server's silence during a command. Neither applies while the connection is idle between
///   commands. Cancelling ``connect(_:)`` returns at once, even during the TCP connect.
/// - Credentials are used for one call and never stored or logged.
///
/// Call ``logout()`` (or ``close()``) when done; a connection that is released without it closes
/// its socket when it is deinitialized.
public actor IMAPConnection {
  let configuration: IMAPConfiguration
  let handles: PipelineHandles
  private var responses: ResponseSequence.AsyncIterator
  let limit: Int

  private var state: State = .ready
  private var tagCounter = 0
  /// The text of the server's BYE, once it sent one: a ``IMAPError/connectionClosed(_:)`` then
  /// carries this text and means the server ended the session, not the network. For the
  /// provider, which words the two differently.
  package private(set) var serverBye: String?
  /// The UID of the FETCH response being read (in a header, change or body stream), for error
  /// reports: set once the response's UID has been read, `nil` before it and between responses.
  /// So an error that names a UID happened inside a FETCH response of that message.
  private var currentUID: UInt32?
  /// Whether a FETCH response of a header or change stream is being read (it started and has
  /// not finished): a response the parser cannot read then concerns that message's data.
  private var readingFetchResponse = false

  /// The server's capabilities in upper case (for example `IMAP4REV1`, `AUTH=PLAIN`,
  /// `CONDSTORE`), as last announced: after the greeting, and again after authentication.
  public internal(set) var capabilities: Set<String> = []
  /// Extensions turned on with ENABLE (for example `QRESYNC`, `CONDSTORE`).
  public internal(set) var enabledExtensions: Set<String> = []
  /// Whether the connection is authenticated.
  public internal(set) var isAuthenticated = false
  /// The mailbox opened by the last successful ``examine(_:)`` or ``select(_:)``.
  public internal(set) var selectedMailbox: SelectedMailbox?

  /// Raw mailbox names from the last LIST, by decoded path, so a name that does not round-trip
  /// through modified UTF-7 is sent back exactly as the server wrote it.
  var rawMailboxNames: [String: [UInt8]] = [:]
  var didEnableExtensions = false
  private var stream: StreamState?
  private var streamCounter = 0
  private var streamReading = false
  /// Test tasks waiting for a stream reader (see ``untilReadingStream()``).
  private var streamReaderWaiters: [AsyncStream<Void>.Continuation] = []

  enum State {
    case ready
    case busy
    case closed(String)
  }

  /// Hands the result of an open to whichever comes first: the open, or the caller's
  /// cancellation.
  private final class OpenRace: Sendable {
    private enum Phase {
      case waiting
      case cancelledEarly
      case installed(CheckedContinuation<PipelineHandles, any Error>)
      case done
    }

    private let phase = Mutex(Phase.waiting)

    /// Stores the continuation; returns `false` (after resuming it) when the caller was already
    /// cancelled.
    func install(_ continuation: CheckedContinuation<PipelineHandles, any Error>) -> Bool {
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
    func finish(_ result: Result<PipelineHandles, any Error>) -> Bool {
      let continuation = phase.withLock {
        phase -> CheckedContinuation<PipelineHandles, any Error>? in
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

  // MARK: Connecting

  /// Connects, reads the greeting and the capabilities.
  ///
  /// - Throws: ``IMAPError/invalidConfiguration(_:)``, ``IMAPError/connectFailed(_:)``,
  ///   ``IMAPError/tlsHandshakeFailed(_:)``, ``IMAPError/connectTimeout``,
  ///   ``IMAPError/connectionClosed(_:)`` (the server refused the connection with BYE), or
  ///   `CancellationError`.
  public static func connect(_ configuration: IMAPConfiguration) async throws -> IMAPConnection {
    try await connect(configuration, transport: PosixTransport())
  }

  /// ``connect(_:)``, setting `serverBye` to the text of the server's BYE when it refused the
  /// connection with one (see ``serverBye``).
  package static func connect(_ configuration: IMAPConfiguration, serverBye: inout String?)
    async throws -> IMAPConnection
  {
    try await connect(configuration, transport: PosixTransport(), serverBye: &serverBye)
  }

  /// Connects through `transport`, timing out on `clock` (tests pass their own of both).
  static func connect(
    _ configuration: IMAPConfiguration, transport: some IMAPTransport,
    clock: TimeoutClock = .system
  ) async throws -> IMAPConnection {
    var serverBye: String?
    return try await connect(
      configuration, transport: transport, clock: clock, serverBye: &serverBye)
  }

  private static func connect(
    _ configuration: IMAPConfiguration, transport: some IMAPTransport,
    clock: TimeoutClock = .system, serverBye: inout String?
  ) async throws -> IMAPConnection {
    try configuration.validate()
    try Task.checkCancellation()
    let handles: PipelineHandles
    do {
      handles = try await openCancellably(configuration, transport: transport, clock: clock)
    } catch {
      throw Self.connectError(error)
    }
    let connection = IMAPConnection(configuration: configuration, handles: handles)
    do {
      try await connection.readGreeting()
    } catch {
      serverBye = await connection.serverBye
      await connection.close()
      if error is CancellationError { throw error }
      throw Self.connectError(error)
    }
    return connection
  }

  /// Opens the transport, returning as soon as the calling task is cancelled.
  ///
  /// SwiftNIO's connect does not observe task cancellation; it would run until it succeeds, fails
  /// or reaches the connect timeout. So the open runs in a task of its own, and a cancelled
  /// caller gets `CancellationError` at once; a channel that opens after that is closed.
  private static func openCancellably(
    _ configuration: IMAPConfiguration, transport: some IMAPTransport, clock: TimeoutClock
  ) async throws -> PipelineHandles {
    let race = OpenRace()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard race.install(continuation) else { return }
        Task {
          do {
            let handles = try await transport.open(configuration, clock: clock)
            if !race.finish(.success(handles)) { handles.channel.close(promise: nil) }
          } catch {
            race.finish(.failure(error))
          }
        }
      }
    } onCancel: {
      race.finish(.failure(CancellationError()))
    }
  }

  private init(configuration: IMAPConfiguration, handles: PipelineHandles) {
    self.configuration = configuration
    self.handles = handles
    self.responses = handles.responses.makeAsyncIterator()
    self.limit = configuration.effectiveResponseSizeLimit
  }

  deinit {
    handles.channel.close(promise: nil)
  }

  /// Bytes of IMAP data received so far (after TLS), for diagnostics and tests.
  nonisolated var bytesReceived: Int {
    handles.statistics.bytesReceived.load(ordering: .relaxed)
  }

  /// Whether reading from the server is paused by back-pressure (for tests).
  nonisolated func isReadingPaused() async -> Bool {
    await handles.control.isPaused()
  }

  /// Checks the running command's timeout now (tests advance their clock, then call this).
  nonisolated func checkTimeout() async {
    await handles.control.checkTimeout()
  }

  private func readGreeting() async throws {
    state = .busy
    let greeting = try await nextResponse()
    switch greeting {
    case .untagged(.conditionalState(.ok(let text))):
      absorbCapabilityCode(text)
    case .untagged(.conditionalState(.preauth(let text))):
      absorbCapabilityCode(text)
      isAuthenticated = true
    case .untagged(.conditionalState(.bye(let text))), .fatal(let text):
      throw fail(IMAPError.connectionClosed(text.text))
    default:
      throw fail(IMAPError.protocolViolation("the server's greeting is not OK, PREAUTH or BYE"))
    }
    finishCommand()
    if capabilities.isEmpty {
      try await refreshCapabilities()
    }
  }

  private static func connectError(_ error: any Error) -> any Error {
    switch error {
    case let error as IMAPError: return error
    case is CancellationError: return error
    case let error as ChannelError:
      if case .connectTimeout = error { return IMAPError.connectTimeout }
      return IMAPError.connectFailed(String(describing: error))
    case is NIOSSLError, is NIOSSLExtraError, is BoringSSLError, is ServerNameVerifier.Mismatch:
      return IMAPError.tlsHandshakeFailed(String(describing: error))
    default:
      return IMAPError.connectFailed(String(describing: error))
    }
  }

  // MARK: Closing

  /// Sends LOGOUT, waits for the server's answer and closes the connection.
  ///
  /// Once LOGOUT was sent, the connection is closed afterwards even when this throws. When
  /// another command or a stream is still running, this throws ``IMAPError/commandInProgress``
  /// like any other call and changes nothing; use ``close()`` to abort a running command.
  public func logout() async throws {
    var sent = false
    defer { if sent { closeChannel(reason: "logged out") } }
    do {
      _ = try await run(.logout, name: "LOGOUT", onSent: { sent = true })
    } catch IMAPError.connectionClosed where serverBye != nil {
      // The server said BYE and closed before the tagged OK: that is a completed logout.
    }
  }

  /// Closes the connection at once, without LOGOUT. A running command or stream fails with
  /// ``IMAPError/connectionClosed(_:)``.
  public func close() {
    closeChannel(reason: "closed by the caller")
  }

  private func closeChannel(reason: String) {
    if case .closed = state { return }
    state = .closed(reason)
    handles.control.endWatch()
    handles.channel.close(promise: nil)
  }

  // MARK: Command machinery

  /// Starts a command: checks the state and cancellation, then sends it.
  func send(_ command: Command) throws -> Command.Tag {
    let tag = Command.Tag(try startCommand())!
    write(.tagged(TaggedCommand(tag: tag, command: command)))
    return tag
  }

  /// Checks the state and cancellation, marks the connection busy, starts the command's
  /// inactivity watch and returns the new tag's text; the caller writes the command.
  func startCommand() throws -> String {
    switch state {
    case .ready: break
    case .busy: throw IMAPError.commandInProgress
    case .closed(let reason): throw IMAPError.connectionUnavailable(reason: reason)
    }
    try Task.checkCancellation()
    state = .busy
    tagCounter += 1
    currentUID = nil
    readingFetchResponse = false
    restartWatch()
    return "A\(tagCounter)"
  }

  /// Starts the running command's inactivity watch again: the time without activity counts
  /// from now (for progress the bridge cannot see, such as the server reading what is sent).
  func restartWatch() {
    handles.control.beginWatch(
      timeout: TimeAmount(configuration.commandInactivityTimeout), error: .inactivityTimeout)
  }

  /// Whether the connection is closed: by the caller, by the server, or after a failure.
  package var isClosed: Bool {
    if case .closed = state { return true }
    return false
  }

  func write(_ part: CommandStreamPart) {
    handles.channel.writeAndFlush(IMAPClientHandler.Message.part(part), promise: nil)
  }

  /// Writes `part` and waits until it was handed to the network, which is after the server's
  /// continuation request when `part` waits for one. Cancelling the calling task closes the
  /// channel (the write then fails).
  func writeAndWait(_ part: CommandStreamPart) async throws {
    let channel = handles.channel
    let written = channel.eventLoop.makePromise(of: Void.self)
    channel.writeAndFlush(IMAPClientHandler.Message.part(part), promise: written)
    try await withTaskCancellationHandler {
      try await written.futureResult.get()
    } onCancel: {
      channel.close(promise: nil)
    }
  }

  /// The next response of the running command. Every failure closes the connection.
  func nextResponse() async throws -> Response {
    do {
      try Task.checkCancellation()
      // The iterator wraps a reference; a local copy reads the same stream.
      var iterator = responses
      let next = try await iterator.next(isolation: self)
      responses = iterator
      guard let response = next else {
        throw IMAPError.connectionClosed(serverBye)
      }
      observe(response)
      return response
    } catch {
      throw fail(error)
    }
  }

  /// Marks the running command as finished; the connection is ready for the next one.
  func finishCommand() {
    guard case .busy = state else { return }
    state = .ready
    handles.control.endWatch()
  }

  /// Closes the connection because of `error` and returns the error to throw (mapped to
  /// ``IMAPError`` unless it is a `CancellationError`).
  func fail(_ error: any Error) -> any Error {
    let mapped = map(error)
    let reason: String =
      switch mapped {
      case is CancellationError: "a command was cancelled"
      default: String(describing: mapped)
      }
    closeChannel(reason: reason)
    return mapped
  }

  private func map(_ error: any Error) -> any Error {
    switch error {
    case let error as IMAPError: return error
    case is CancellationError: return error
    case is ByteToMessageDecoderError.PayloadTooLargeError:
      return IMAPError.responseTooLarge(limit: limit, uid: currentUID)
    case let error as IMAPDecoderError:
      if error.parserError is ExceededLiteralSizeLimitError {
        return IMAPError.responseTooLarge(limit: limit, uid: currentUID)
      }
      let detail = "unparseable response: \(error.parserError)"
      if readingFetchResponse {
        // Inside one message's FETCH response: what the parser could not read is that
        // message's data (a BODYSTRUCTURE of thousands of parts, for example).
        return IMAPError.unreadableMessageData(uid: currentUID, detail: detail)
      }
      return IMAPError.protocolViolation(detail)
    case is UnexpectedResponse, is UnexpectedContinuationRequest:
      return IMAPError.protocolViolation(String(describing: error))
    case let error as NIOSSLError:
      if case .uncleanShutdown = error { return IMAPError.connectionClosed(serverBye) }
      return IMAPError.tlsHandshakeFailed(String(describing: error))
    case is NIOSSLExtraError, is BoringSSLError, is ServerNameVerifier.Mismatch:
      return IMAPError.tlsHandshakeFailed(String(describing: error))
    default:
      return IMAPError.connectionClosed(serverBye ?? String(describing: error))
    }
  }

  /// Bookkeeping for responses that can arrive during any command.
  private func observe(_ response: Response) {
    switch response {
    case .untagged(.capabilityData(let list)):
      capabilities = Set(list.map { String($0).uppercased() })
    case .untagged(.enableData(let list)):
      enabledExtensions.formUnion(list.map { String($0).uppercased() })
    case .untagged(.conditionalState(.bye(let text))), .fatal(let text):
      serverBye = text.text
    case .untagged(.conditionalState(.ok(let text))), .untagged(.conditionalState(.no(let text))):
      absorbCapabilityCode(text)
    case .untagged(.mailboxData(.exists(let count))):
      selectedMailbox?.messageCount = count
    default:
      break
    }
  }

  private func absorbCapabilityCode(_ text: ResponseText) {
    if case .capability(let list) = text.code {
      capabilities = Set(list.map { String($0).uppercased() })
    }
  }

  /// Runs a command to its tagged response, passing every other response to `handle`.
  /// NO and BAD become ``IMAPError/commandFailed(command:response:)``.
  ///
  /// `onSent` runs once the command was actually sent: state that depends on the command (the
  /// selected mailbox, for example) changes there, so a call refused before sending (another
  /// command running, cancellation, a closed connection) leaves everything as it was.
  @discardableResult
  func run(_ command: Command, name: String, onSent: () -> Void = {}) async throws
    -> ResponseText
  {
    try await run(command, name: name, onSent: onSent) { _ in }
  }

  /// ``run(_:name:onSent:)`` with every untagged response passed to `handle`.
  @discardableResult
  func run(
    _ command: Command, name: String, onSent: () -> Void = {},
    _ handle: (Response) throws -> Void
  ) async throws -> ResponseText {
    let tag = try send(command)
    onSent()
    while true {
      let response = try await nextResponse()
      if case .tagged(let tagged) = response {
        return try complete(tagged, tag: tag, name: name)
      }
      do {
        try handle(response)
      } catch {
        throw fail(error)
      }
    }
  }

  /// Ends a command on its tagged response.
  func complete(_ tagged: TaggedResponse, tag: Command.Tag, name: String) throws -> ResponseText {
    guard tagged.tag == tag else {
      throw fail(
        IMAPError.protocolViolation("a tagged response for \(tagged.tag), expected \(tag)"))
    }
    finishCommand()
    switch tagged.state {
    case .ok(let text):
      absorbCapabilityCode(text)
      return text
    case .no(let text):
      throw IMAPError.commandFailed(command: name, response: Self.response(.no, text))
    case .bad(let text):
      throw IMAPError.commandFailed(command: name, response: Self.response(.bad, text))
    }
  }

  static func response(_ status: ServerResponse.Status, _ text: ResponseText) -> ServerResponse {
    ServerResponse(status: status, code: text.code.map { "\($0)" }, text: text.text)
  }

  func refreshCapabilities() async throws {
    try await run(.capability, name: "CAPABILITY")
  }

  // MARK: Streams

  /// The state of the streamed command that currently occupies the connection.
  struct StreamState {
    var id: Int
    var tag: Command.Tag
    var name: String
    var ended = false
    /// The FETCH response being read, and its sequence number.
    var assembly: FetchAssembly?
    var responseSequence: UInt32?
    var payload: Payload

    enum Payload {
      case headers(HeaderFetch)
      case changes
      case body(BodyFetch)
    }
  }

  /// A header fetch: what was asked for, and messages whose attributes have arrived only in part
  /// (a server may split one message's data over several FETCH responses).
  struct HeaderFetch {
    var items: HeaderItems
    var withModSequence: Bool
    /// Incomplete messages by UID, with their sequence numbers.
    var partial: [UInt32: (sequence: UInt32?, assembly: FetchAssembly)] = [:]
  }

  /// A body fetch: the UID asked for, and what the responses so far carried.
  struct BodyFetch {
    var uid: UInt32
    /// Whether a response carried the message's `BODY[]` (or NIL for it).
    var sawBody = false
    /// Whether body bytes are being streamed now.
    var inBody = false
    /// The UID of the response being read, once it arrived.
    var responseUID: UInt32?
    /// Whether the response being read carries `BODY[]`.
    var responseHasBody = false
  }

  func startStream(_ command: Command, name: String, payload: StreamState.Payload) throws -> Int {
    let tag = try send(command)
    streamCounter += 1
    stream = StreamState(id: streamCounter, tag: tag, name: name, payload: payload)
    return streamCounter
  }

  /// Called when a stream's closure has returned or thrown.
  func endStream(_ id: Int) {
    guard let current = stream, current.id == id else { return }
    stream = nil
    if !current.ended, case .busy = state {
      closeChannel(reason: "a streamed result was left before its end")
    }
  }

  /// Returns once a task is reading the current stream, waiting for its next element, or when
  /// the calling task is cancelled (for tests).
  func untilReadingStream() async {
    if streamReading { return }
    let (reading, continuation) = AsyncStream.makeStream(of: Void.self)
    streamReaderWaiters.append(continuation)
    for await _ in reading { return }
  }

  private func currentStream(_ id: Int) throws -> StreamState {
    guard let current = stream, current.id == id else {
      throw IMAPError.invalidArgument("a stream was used outside the closure it was given to")
    }
    return current
  }

  /// Reads responses of the current stream until `emit` produces an element, or the command
  /// ends (then `nil`).
  private func nextElement<Element>(
    _ id: Int, _ emit: (inout StreamState, Response) throws -> Element?
  ) async throws -> Element? {
    var current = try currentStream(id)
    if current.ended { return nil }
    // Two tasks reading one stream would interleave the halves of responses (and swift-nio's
    // sequence allows only one waiting reader): the second is refused.
    guard !streamReading else { throw IMAPError.streamReadConcurrently }
    streamReading = true
    for waiter in streamReaderWaiters { waiter.finish() }
    streamReaderWaiters.removeAll()
    defer {
      streamReading = false
      if stream?.id == id { stream = current }
    }
    while true {
      let response = try await nextResponse()
      if case .tagged(let tagged) = response {
        current.ended = true
        _ = try complete(tagged, tag: current.tag, name: current.name)
        do {
          return try finalElement(current)
        } catch let error as IMAPError {
          if case .messageNotFound = error { throw error }
          throw fail(error)
        }
      }
      do {
        if let element = try emit(&current, response) { return element }
      } catch {
        throw fail(error)
      }
    }
  }

  /// What a stream yields after its tagged OK: nothing, except a body stream whose message did
  /// not exist, and a header fetch that left a message incomplete.
  private func finalElement<Element>(_ current: StreamState) throws -> Element? {
    switch current.payload {
    case .body(let body) where !body.sawBody:
      throw IMAPError.messageNotFound(uid: body.uid)
    case .headers(let fetch):
      // Flag updates (UID, FLAGS, MODSEQ only) are unsolicited and ignored; a message with some
      // of the header data but not all would otherwise be lost silently.
      if let uid = fetch.partial.filter({ $0.value.assembly.hasHeaderData }).keys.min() {
        throw IMAPError.unreadableMessageData(
          uid: uid, detail: "its FETCH data is incomplete at the end of the command")
      }
    default:
      break
    }
    return nil
  }

  /// Applies a FETCH event to the stream's assembly and returns the finished assembly at the
  /// end of a FETCH response.
  private func assemble(_ current: inout StreamState, _ event: FetchResponse) -> FetchAssembly? {
    switch event {
    case .start(let sequence):
      current.assembly = FetchAssembly()
      current.responseSequence = sequence.rawValue
      readingFetchResponse = true
    case .startUID(let uid):
      current.assembly = FetchAssembly()
      current.assembly?.uid = uid.rawValue
      current.responseSequence = nil
      currentUID = uid.rawValue
      readingFetchResponse = true
    case .simpleAttribute(let attribute):
      current.assembly?.add(attribute)
      if case .uid(let uid) = attribute { currentUID = uid.rawValue }
    case .streamingBegin(let kind, _):
      current.assembly?.streaming = kind
      if FetchAssembly.isReferencesSection(kind) { current.assembly?.referencesField = [] }
    case .streamingBytes(let bytes):
      if let kind = current.assembly?.streaming, FetchAssembly.isReferencesSection(kind) {
        current.assembly?.appendReferences(bytes.readableBytesView, limit: limit)
      }
    case .streamingEnd:
      current.assembly?.streaming = nil
    case .finish:
      let finished = current.assembly
      current.assembly = nil
      currentUID = nil
      readingFetchResponse = false
      return finished
    }
    return nil
  }

  func nextHeader(_ id: Int) async throws -> FetchedHeader? {
    try await nextElement(id) { current, response in
      guard case .headers(var fetch) = current.payload else { return nil }
      defer { current.payload = .headers(fetch) }
      switch response {
      case .fetch(let event):
        let sequence = current.responseSequence
        guard let finished = assemble(&current, event) else { return nil }
        return try Self.collect(finished, sequence: sequence, into: &fetch)
      case .untagged(.messageData(.expunge(let expunged))):
        // Later sequence numbers move down by one.
        for (uid, entry) in fetch.partial {
          guard let sequence = entry.sequence else { continue }
          if sequence == expunged.rawValue {
            fetch.partial[uid]?.sequence = nil
          } else if sequence > expunged.rawValue {
            fetch.partial[uid]?.sequence = sequence - 1
          }
        }
        return nil
      default:
        return nil
      }
    }
  }

  /// Adds one FETCH response to a header fetch and returns the message once all its requested
  /// attributes have arrived, possibly over several responses.
  ///
  /// A response is matched to its message by UID, or, when it carries none (an unsolicited flag
  /// update), by sequence number to a message still incomplete; a response without a UID that
  /// matches nothing cannot belong to the result and is ignored.
  static func collect(
    _ response: FetchAssembly, sequence: UInt32?, into fetch: inout HeaderFetch
  ) throws -> FetchedHeader? {
    let uid: UInt32
    if let known = response.uid {
      uid = known
    } else if let sequence,
      let match = fetch.partial.first(where: { $0.value.sequence == sequence })?.key
    {
      uid = match
    } else {
      return nil
    }
    var merged = fetch.partial[uid]?.assembly ?? FetchAssembly()
    merged.merge(response)
    merged.uid = uid
    guard merged.isComplete(items: fetch.items, withModSequence: fetch.withModSequence) else {
      fetch.partial[uid] = (sequence ?? fetch.partial[uid]?.sequence, merged)
      return nil
    }
    fetch.partial[uid] = nil
    guard let header = merged.header(items: fetch.items) else {
      throw IMAPError.unreadableMessageData(
        uid: uid, detail: "its FETCH data has an invalid UID or INTERNALDATE")
    }
    return header
  }

  func nextChange(_ id: Int) async throws -> MailboxChange? {
    try await nextElement(id) { current, response in
      switch response {
      case .untagged(.messageData(.vanishedEarlier(let set))),
        .untagged(.messageData(.vanished(let set))):
        return set.isEmpty ? nil : .vanished(Self.ranges(set))
      case .fetch(let event):
        return assemble(&current, event)?.change()
      default:
        return nil
      }
    }
  }

  func nextBodyChunk(_ id: Int) async throws -> Data? {
    try await nextElement(id) { current, response in
      guard case .fetch(let event) = response, case .body(var body) = current.payload else {
        return nil
      }
      defer { current.payload = .body(body) }
      switch event {
      case .start:
        body.responseUID = nil
        body.responseHasBody = false
        currentUID = nil
      case .startUID(let uid):
        body.responseUID = uid.rawValue
        body.responseHasBody = false
        currentUID = uid.rawValue
      case .simpleAttribute(.uid(let uid)):
        body.responseUID = uid.rawValue
        currentUID = uid.rawValue
        try Self.checkBodyUID(body)
      case .streamingBegin(let kind, _):
        if case .body(let section, _) = kind, section == SectionSpecifier() {
          body.responseHasBody = true
          try Self.checkBodyUID(body)
          body.sawBody = true
          body.inBody = true
        }
      case .streamingBytes(let bytes) where body.inBody:
        return Data(bytes.readableBytesView)
      case .streamingEnd:
        body.inBody = false
      case .simpleAttribute(.nilBody(let kind)):
        if case .body(let section, _) = kind, section == SectionSpecifier() {
          body.responseHasBody = true
          try Self.checkBodyUID(body)
          body.sawBody = true
        }
      case .finish:
        currentUID = nil
        if body.responseHasBody, body.responseUID == nil {
          throw IMAPError.protocolViolation(
            "the server sent BODY[] without the message's UID (asked for UID \(body.uid))")
        }
      default:
        break
      }
      return nil
    }
  }

  /// Throws when the response carrying `BODY[]` is for another message than the one asked for.
  private static func checkBodyUID(_ body: BodyFetch) throws {
    if body.responseHasBody, let received = body.responseUID, received != body.uid {
      throw IMAPError.protocolViolation(
        "asked for the body of UID \(body.uid), the server sent UID \(received)")
    }
  }

  static func ranges(_ set: UIDSet) -> [ClosedRange<UInt32>] {
    set.ranges.map { $0.range.lowerBound.rawValue...$0.range.upperBound.rawValue }
  }

  static func uidSet(_ ranges: [ClosedRange<UInt32>]) throws -> LastCommandSet<UID> {
    guard !ranges.isEmpty, ranges.allSatisfy({ $0.lowerBound >= 1 }) else {
      throw IMAPError.invalidArgument("UID ranges must be non-empty and start at 1 or above")
    }
    let set = UIDSet(
      ranges.map { UIDRange(UID(rawValue: $0.lowerBound)...UID(rawValue: $0.upperBound)) })
    guard let nonEmpty = MessageIdentifierSetNonEmpty(set: set) else {
      throw IMAPError.invalidArgument("UID ranges must be non-empty")
    }
    return .set(nonEmpty)
  }
}

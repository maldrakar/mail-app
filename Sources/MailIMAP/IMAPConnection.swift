import Foundation
import MailModel
import NIOCore
import NIOIMAP
import NIOSSL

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
///   response is not read and the connection is **closed**.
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
/// - Timeouts: ``IMAPConfiguration/connectTimeout`` bounds connecting;
///   ``IMAPConfiguration/commandInactivityTimeout`` bounds the server's silence during a command.
///   Neither applies while the connection is idle between commands.
/// - Credentials are used for one call and never stored or logged.
///
/// Call ``logout()`` (or ``close()``) when done; a connection that is released without it closes
/// its socket when it is deinitialized.
public actor IMAPConnection {
  let configuration: IMAPConfiguration
  private let handles: PipelineHandles
  private var responses: ResponseSequence.AsyncIterator
  let limit: Int

  private var state: State = .ready
  private var tagCounter = 0
  private var serverBye: String?
  /// The UID of the FETCH response being read, for error reports.
  private var currentUID: UInt32?

  /// The server's capabilities in upper case (for example `IMAP4REV1`, `AUTH=PLAIN`,
  /// `CONDSTORE`), as last announced: after the greeting, and again after authentication.
  public internal(set) var capabilities: Set<String> = []
  /// Extensions turned on with ENABLE (for example `QRESYNC`, `CONDSTORE`).
  public internal(set) var enabledExtensions: Set<String> = []
  /// Whether the connection is authenticated.
  public internal(set) var isAuthenticated = false
  /// The mailbox opened by the last successful ``examine(_:)``.
  public internal(set) var selectedMailbox: SelectedMailbox?

  /// Raw mailbox names from the last LIST, by decoded path, so a name that does not round-trip
  /// through modified UTF-7 is sent back exactly as the server wrote it.
  var rawMailboxNames: [String: [UInt8]] = [:]
  var didEnableExtensions = false
  private var stream: StreamState?
  private var streamCounter = 0

  enum State {
    case ready
    case busy
    case closed(String)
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

  static func connect(
    _ configuration: IMAPConfiguration, transport: some IMAPTransport
  ) async throws -> IMAPConnection {
    try configuration.validate()
    try Task.checkCancellation()
    let handles: PipelineHandles
    do {
      handles = try await transport.open(configuration)
    } catch {
      throw Self.connectError(error)
    }
    let connection = IMAPConnection(configuration: configuration, handles: handles)
    do {
      try await connection.readGreeting()
    } catch {
      await connection.close()
      if error is CancellationError { throw error }
      throw Self.connectError(error)
    }
    return connection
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
    case is NIOSSLError, is NIOSSLExtraError, is BoringSSLError:
      return IMAPError.tlsHandshakeFailed(String(describing: error))
    default:
      return IMAPError.connectFailed(String(describing: error))
    }
  }

  // MARK: Closing

  /// Sends LOGOUT, waits for the server's answer and closes the connection. The connection is
  /// closed afterwards even when this throws.
  public func logout() async throws {
    defer { closeChannel(reason: "logged out") }
    do {
      _ = try await run(.logout, name: "LOGOUT")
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
    switch state {
    case .ready: break
    case .busy: throw IMAPError.commandInProgress
    case .closed(let reason): throw IMAPError.connectionUnavailable(reason: reason)
    }
    try Task.checkCancellation()
    state = .busy
    tagCounter += 1
    let tag = Command.Tag("A\(tagCounter)")!
    currentUID = nil
    handles.control.beginWatch(
      timeout: TimeAmount(configuration.commandInactivityTimeout), error: .inactivityTimeout)
    write(.tagged(TaggedCommand(tag: tag, command: command)))
    return tag
  }

  func write(_ part: CommandStreamPart) {
    handles.channel.writeAndFlush(IMAPClientHandler.Message.part(part), promise: nil)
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
      return IMAPError.protocolViolation("unparseable response: \(error.parserError)")
    case is UnexpectedResponse, is UnexpectedContinuationRequest:
      return IMAPError.protocolViolation(String(describing: error))
    case let error as NIOSSLError:
      if case .uncleanShutdown = error { return IMAPError.connectionClosed(serverBye) }
      return IMAPError.tlsHandshakeFailed(String(describing: error))
    case is NIOSSLExtraError, is BoringSSLError:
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
  @discardableResult
  func run(
    _ command: Command, name: String, _ handle: (Response) throws -> Void = { _ in }
  ) async throws -> ResponseText {
    let tag = try send(command)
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
    var assembly: FetchAssembly?
    var payload: Payload

    enum Payload {
      case headers(HeaderItems)
      case changes
      case body(uid: UInt32, sawBody: Bool, inBody: Bool)
    }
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
    defer { if stream?.id == id { stream = current } }
    while true {
      let response = try await nextResponse()
      if case .tagged(let tagged) = response {
        current.ended = true
        _ = try complete(tagged, tag: current.tag, name: current.name)
        return try finalElement(current)
      }
      do {
        if let element = try emit(&current, response) { return element }
      } catch {
        throw fail(error)
      }
    }
  }

  /// What a stream yields after its tagged OK: nothing, except a body stream whose message did
  /// not exist.
  private func finalElement<Element>(_ current: StreamState) throws -> Element? {
    if case .body(let uid, let sawBody, _) = current.payload, !sawBody {
      throw IMAPError.messageNotFound(uid: uid)
    }
    return nil
  }

  /// Applies a FETCH event to the stream's assembly and returns the finished assembly at the
  /// end of a FETCH response.
  private func assemble(_ current: inout StreamState, _ event: FetchResponse) -> FetchAssembly? {
    switch event {
    case .start, .startUID:
      current.assembly = FetchAssembly()
      if case .startUID(let uid) = event { current.assembly?.uid = uid.rawValue }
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
      return finished
    }
    return nil
  }

  func nextHeader(_ id: Int) async throws -> FetchedHeader? {
    try await nextElement(id) { current, response in
      guard case .fetch(let event) = response, case .headers(let items) = current.payload,
        let finished = assemble(&current, event)
      else { return nil }
      return finished.header(items: items)
    }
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
      guard case .fetch(let event) = response,
        case .body(let uid, let sawBody, let inBody) = current.payload
      else { return nil }
      switch event {
      case .streamingBegin(let kind, _):
        if case .body(let section, _) = kind, section == SectionSpecifier() {
          current.payload = .body(uid: uid, sawBody: true, inBody: true)
        }
      case .streamingBytes(let bytes) where inBody:
        return Data(bytes.readableBytesView)
      case .streamingEnd:
        current.payload = .body(uid: uid, sawBody: sawBody, inBody: false)
      case .simpleAttribute(.nilBody(let kind)):
        if case .body(let section, _) = kind, section == SectionSpecifier() {
          current.payload = .body(uid: uid, sawBody: true, inBody: false)
        }
      default:
        break
      }
      return nil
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

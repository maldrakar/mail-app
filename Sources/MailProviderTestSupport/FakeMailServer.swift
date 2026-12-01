import Foundation
import MailModel
import MailProvider
import Synchronization

/// An in-memory mail server for one account, behind the provider interface, for unit tests of
/// code that uses ``MailProvider/MailProvider`` (the sync engine).
///
/// Tests set up mailboxes and messages, change them between calls as another client would
/// (flags, removals, new mail, a validity reset), script failures, and read back the calls the
/// code under test made. ``FakeMailProvider`` opens sessions on it; sessions follow the
/// ``MailProvider/MailProviderSession`` contract (one operation at a time, validity checks,
/// newest-first batches, the change-cursor fallback, ended sessions).
///
/// Everything is synchronous and deterministic: no clocks, no network. Each instance is
/// independent; use one per account.
public final class FakeMailServer: Sendable {
  /// A call a session received, in order, for assertions.
  public enum Call: Hashable, Sendable {
    case openSession
    case listMailboxes
    case status(String)
    case messageUIDs(String)
    case fetchHeaders(String, uids: MessageUIDSet, options: HeaderFetchOptions)
    case fetchChanges(String, since: SyncPoint, known: MessageUIDSet)
    case fetchBody(String, uid: UInt32)
    case close
  }

  /// An operation a scripted failure applies to.
  public enum Operation: Hashable, Sendable {
    case openSession
    case listMailboxes
    case status
    case messageUIDs
    case fetchHeaders
    case fetchChanges
    case fetchBody
  }

  struct StoredMessage: Sendable {
    var header: MessageHeader
    var body: Data
    var modSequence: UInt64
  }

  struct MailboxState: Sendable {
    var info: ProviderMailbox
    var validity: UInt32
    var nextUID: UInt32 = 1
    var highestModSequence: UInt64 = 1
    var messages: [UInt32: StoredMessage] = [:]
    /// Removed UIDs with the mod-sequence of their removal.
    var removed: [(uid: UInt32, modSequence: UInt64)] = []
    /// Messages whose full header is too large for the provider's limits, with whether the
    /// error names them in a batch of several messages.
    var oversized: [UInt32: Bool] = [:]

    mutating func bump() -> UInt64 {
      highestModSequence += 1
      return highestModSequence
    }

    var uids: MessageUIDSet { MessageUIDSet(uids: messages.keys) }
  }

  struct Failure: Sendable {
    var operation: Operation
    var afterElements: Int
    var error: MailProviderError
  }

  struct State: Sendable {
    var order: [String] = []
    var mailboxes: [String: MailboxState] = [:]
    var supportsChangeCursors: Bool
    var nextValidity: UInt32 = 1_000
    var failures: [Failure] = []
    var calls: [Call] = []
  }

  let state: Mutex<State>

  /// The mailboxes a new server has by default: an inbox and the usual special mailboxes.
  public static let standardMailboxes: [ProviderMailbox] = [
    mailbox("INBOX", role: .inbox),
    mailbox("Sent", role: .sent),
    mailbox("Drafts", role: .drafts),
    mailbox("Trash", role: .trash),
    mailbox("Junk", role: .junk),
    mailbox("Archive", role: .archive),
  ]

  /// A mailbox description with `/` as the delimiter and the parent derived from the path.
  public static func mailbox(_ path: String, role: MailboxRole = .none, isSelectable: Bool = true)
    -> ProviderMailbox
  {
    let parent = path.range(of: "/", options: .backwards).map { String(path[..<$0.lowerBound]) }
    return ProviderMailbox(
      descriptor: MailboxDescriptor(path: path, delimiter: "/", role: role), parentPath: parent,
      isSelectable: isSelectable)
  }

  /// Creates a server with `mailboxes`, all empty.
  ///
  /// - Parameter supportsChangeCursors: Whether mailboxes keep a change history (like IMAP
  ///   QRESYNC). Without it, ``MailProvider/MailboxStatus/changeCursor`` is `nil` and changes
  ///   are found by the fallback (every UID and every flag).
  public init(
    mailboxes: [ProviderMailbox] = FakeMailServer.standardMailboxes,
    supportsChangeCursors: Bool = true
  ) {
    state = Mutex(State(supportsChangeCursors: supportsChangeCursors))
    for mailbox in mailboxes { addMailbox(mailbox) }
  }

  // MARK: Setting up and changing the server

  /// Adds a mailbox (replacing one with the same path).
  public func addMailbox(_ mailbox: ProviderMailbox) {
    state.withLock { state in
      if state.mailboxes[mailbox.path] == nil { state.order.append(mailbox.path) }
      state.nextValidity += 1
      state.mailboxes[mailbox.path] = MailboxState(info: mailbox, validity: state.nextValidity)
    }
  }

  /// Deletes a mailbox and its messages.
  public func deleteMailbox(_ path: String) {
    state.withLock { state in
      state.mailboxes[path] = nil
      state.order.removeAll { $0 == path }
    }
  }

  /// Adds a message to a mailbox and returns its UID. `header.uid` is ignored: the server
  /// assigns the next UID. Without a `body`, a small one is made from the header.
  @discardableResult
  public func append(_ header: MessageHeader, body: Data? = nil, to path: String) -> UInt32 {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path] else {
        preconditionFailure("FakeMailServer: no mailbox \(path)")
      }
      let uid = mailbox.nextUID
      mailbox.nextUID += 1
      var stored = header
      stored.uid = uid
      let modSequence = mailbox.bump()
      mailbox.messages[uid] = StoredMessage(
        header: stored, body: body ?? Self.defaultBody(stored), modSequence: modSequence)
      state.mailboxes[path] = mailbox
      return uid
    }
  }

  /// Adds `count` messages made by ``sampleHeader(_:)`` and returns their UIDs.
  @discardableResult
  public func appendMessages(_ count: Int, to path: String) -> [UInt32] {
    (0..<count).map { append(Self.sampleHeader($0 + 1), to: path) }
  }

  /// A simple header: subject "Message `index`", received `index` minutes after a fixed date.
  public static func sampleHeader(_ index: Int) -> MessageHeader {
    MessageHeader(
      uid: 1, messageIDHeader: "<m\(index)@example.test>", subject: "Message \(index)",
      from: [EmailAddress(name: "Sender", address: "sender@example.test")],
      to: [EmailAddress(address: "alice@example.test")],
      receivedDate: Date(timeIntervalSince1970: 1_780_000_000 + TimeInterval(index * 60)),
      size: 100)
  }

  /// Replaces a message's flags and keywords, as another client would.
  public func setFlags(
    _ flags: MessageFlags, keywords: Set<String> = [], uid: UInt32, in path: String
  ) {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path], mailbox.messages[uid] != nil else { return }
      let modSequence = mailbox.bump()
      mailbox.messages[uid]?.header.flags = flags
      mailbox.messages[uid]?.header.keywords = keywords
      mailbox.messages[uid]?.modSequence = modSequence
      state.mailboxes[path] = mailbox
    }
  }

  /// Removes messages (expunge). UIDs that do not exist are ignored.
  public func remove(_ uids: MessageUIDSet, from path: String) {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path] else { return }
      for uid in mailbox.uids.intersection(uids).ascending {
        mailbox.messages[uid] = nil
        mailbox.removed.append((uid, mailbox.bump()))
      }
      state.mailboxes[path] = mailbox
    }
  }

  /// Gives a mailbox a new validity and renumbers its messages from UID 1 (in their old
  /// order), as a server does when it rebuilds a mailbox. The change history is lost.
  public func resetValidity(of path: String) {
    state.withLock { state in
      guard var mailbox = state.mailboxes[path] else { return }
      state.nextValidity += 1
      mailbox.validity = state.nextValidity
      var renumbered: [UInt32: StoredMessage] = [:]
      var next: UInt32 = 1
      for uid in mailbox.messages.keys.sorted() {
        var message = mailbox.messages[uid]!
        message.header.uid = next
        renumbered[next] = message
        next += 1
      }
      mailbox.messages = renumbered
      mailbox.nextUID = next
      mailbox.removed = []
      state.mailboxes[path] = mailbox
    }
  }

  /// Makes a message's full header too large for the provider's limits, as a real server's
  /// message with thousands of recipients is: a full-detail header fetch whose batch holds it
  /// throws ``MailProvider/MailProviderError/Kind/messageTooLarge``, delivers nothing of that
  /// batch, and ends the session. Minimal-detail fetches are not affected.
  ///
  /// - Parameter reportsUID: Whether the error names the message
  ///   (``MailProvider/MailProviderError/uid``). With `false`, it names the message only when
  ///   the batch holds that one message, and is `nil` otherwise, as with an IMAP server that
  ///   sends the oversized data before the message's UID.
  public func makeHeaderTooLarge(uid: UInt32, in path: String, reportsUID: Bool = true) {
    state.withLock { $0.mailboxes[path]?.oversized[uid] = reportsUID }
  }

  /// Turns the change history on or off for every mailbox.
  public func setSupportsChangeCursors(_ supported: Bool) {
    state.withLock { $0.supportsChangeCursors = supported }
  }

  // MARK: Scripted failures

  /// Makes the next call of `operation` fail with `error`: at once when `afterElements` is 0,
  /// otherwise its stream throws after delivering that many elements (batches for headers,
  /// changes, or body chunks). The failure stands for anything that goes wrong while the next
  /// element is being produced, a connection dropped halfway through a batch included: as with
  /// the IMAP provider, nothing of that element is delivered. Failures are used once, in the
  /// order they were added. When `error.sessionEnded` is set, the session ends as a real one
  /// would.
  public func failNext(
    _ operation: Operation, with error: MailProviderError, afterElements: Int = 0
  ) {
    state.withLock {
      $0.failures.append(Failure(operation: operation, afterElements: afterElements, error: error))
    }
  }

  // MARK: Reading the server

  /// The calls sessions received so far, in order.
  public var calls: [Call] { state.withLock { $0.calls } }

  /// The UIDs of a mailbox's messages.
  public func uids(in path: String) -> MessageUIDSet {
    state.withLock { $0.mailboxes[path]?.uids ?? MessageUIDSet() }
  }

  /// A message's stored header (with its current flags), or `nil`.
  public func header(uid: UInt32, in path: String) -> MessageHeader? {
    state.withLock { $0.mailboxes[path]?.messages[uid]?.header }
  }

  /// The status a session would report for a mailbox, or `nil` when it does not exist.
  public func status(of path: String) -> MailboxStatus? {
    state.withLock { state in state.mailboxes[path].map { Self.status($0, state) } }
  }

  // MARK: Internals for sessions

  static func status(_ mailbox: MailboxState, _ state: State) -> MailboxStatus {
    MailboxStatus(
      path: mailbox.info.path, validity: MailboxValidity(uidValidity: mailbox.validity),
      changeCursor: state.supportsChangeCursors
        ? ChangeCursor(modSequence: mailbox.highestModSequence) : nil,
      messageCount: mailbox.messages.count, nextUID: mailbox.nextUID)
  }

  static func defaultBody(_ header: MessageHeader) -> Data {
    Data(
      ("Subject: \(header.subject ?? "")\r\nMessage-ID: \(header.messageIDHeader ?? "")\r\n\r\n"
        + "Body of UID \(header.uid).\r\n").utf8)
  }

  /// Records a call and takes the first scripted failure for `operation`, if any.
  func record(_ call: Call, _ operation: Operation) -> Failure? {
    state.withLock { state in
      state.calls.append(call)
      guard let index = state.failures.firstIndex(where: { $0.operation == operation }) else {
        return nil
      }
      return state.failures.remove(at: index)
    }
  }

  /// Runs `body` with the mailbox at `path` (inbox spelling normalised), or throws
  /// ``MailProvider/MailProviderError/Kind/mailboxNotFound``.
  func withMailbox<T>(_ path: String, _ body: (MailboxState, State) throws -> T) throws -> T {
    let path = path.uppercased() == "INBOX" ? "INBOX" : path
    return try state.withLock { state in
      guard let mailbox = state.mailboxes[path] else {
        throw MailProviderError(.mailboxNotFound, "no mailbox \(path)", sessionEnded: false)
      }
      guard mailbox.info.isSelectable else {
        throw MailProviderError(
          .permanent, "the mailbox \(path) cannot be opened", sessionEnded: false)
      }
      return try body(mailbox, state)
    }
  }

  /// The mailboxes in the order they were added.
  var mailboxList: [ProviderMailbox] {
    state.withLock { state in state.order.compactMap { state.mailboxes[$0]?.info } }
  }
}

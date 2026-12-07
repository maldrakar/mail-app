import Dispatch
import GRDB
import Synchronization

/// The store's observations (``MailDatabase/observe(scheduling:_:)``): which writes change what
/// each one reads, and its fetches.
///
/// A GRDB value observation registers a transaction observer of its own on the writing
/// connection, and GRDB asks each of them about each statement a write runs: with the fifty
/// pages of a long message list open, that alone made a batch of 500 headers ten times slower to
/// write. Here one recorder (``ChangeRecorder``) watches the writes for every observation:
/// during a transaction it notes the tables that changed (and the columns of those only
/// updated), and the rows of `message` it inserted, updated or deleted (up to
/// ``describedMessageRows``); once the transaction committed it hands them to a queue of its
/// own, which starts the fetch of each observation whose region they touch, on a reader
/// connection. A write waits for none of it.
///
/// An observation of message rows (a page of a message list) also says which rows its value
/// depends on (``MessageRowInterest``), and fetches again after a change of `message` only when
/// that change can alter them. For those, the queue reads once per commit, on a reader, where
/// the rows the commit inserted or updated now are (``MessageRowChanges``), for all of them.
final class StoreObservations: Sendable {
  /// The most rows of `message` one transaction may change for the observations to be told
  /// which: a write that changes more counts as a change of every row, and every observation of
  /// message rows fetches again. Sync writes 500 headers at a time.
  static let describedMessageRows = 1_000

  /// What one observation does with a committed change.
  private struct Observer {
    /// Whether it narrows the changes of `message` to the rows it read, and so needs to know
    /// where the changed rows are.
    var narrows: Bool
    var changed: @Sendable (StoreChange) -> Void
  }

  private let writer: any DatabaseWriter
  /// The observations, by identifier.
  private let observers = Mutex<(next: Int, byID: [Int: Observer])>((0, [:]))
  /// Hands each committed change to the observations, in the order of the commits.
  private let queue = DispatchQueue(label: "MailStore.StoreObservations")

  /// Starts watching the writes of `writer`, from now on and for as long as it is open.
  init(writer: any DatabaseWriter) {
    self.writer = writer
    // Weak: the writer keeps the recorder for as long as it is open, and the observations keep
    // the writer. The block on the queue holds it weakly too.
    let recorder = ChangeRecorder(messageRowLimit: Self.describedMessageRows) {
      [weak self] transaction in
      guard let self else { return }
      queue.async { [weak self] in self?.committed(transaction) }
    }
    writer.add(transactionObserver: recorder, extent: .databaseLifetime)
  }

  /// Calls `changed` with every change committed from now on, on the queue of the observations,
  /// until the returned identifier is passed to ``remove(_:)``. With `narrows`, the changes of
  /// `message` say which rows changed and where they are now, when they can.
  func add(narrows: Bool = false, _ changed: @escaping @Sendable (StoreChange) -> Void) -> Int {
    observers.withLock { observers in
      let id = observers.next
      observers.next += 1
      observers.byID[id] = Observer(narrows: narrows, changed: changed)
      return id
    }
  }

  func remove(_ id: Int) {
    _ = observers.withLock { $0.byID.removeValue(forKey: id) }
  }

  /// Runs `body` with a reader connection, after every write committed before the call.
  func read(_ body: @escaping @Sendable (Result<Database, any Error>) -> Void) {
    writer.asyncRead(body)
  }

  /// Returns once every change committed before the call has been handed to the observations
  /// (each fetch it caused has started, or been asked for). For tests.
  func handedOver() async {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume() }
    }
  }

  private func committed(_ transaction: CommittedTransaction) {
    let observers = observers.withLock { Array($0.byID.values) }
    var change = StoreChange(events: transaction.events, messageRows: nil)
    if let rows = transaction.messageRows, observers.contains(where: \.narrows) {
      change.messageRows = describe(rows)
    }
    for observer in observers { observer.changed(change) }
  }

  /// The rows of `message` a transaction changed, with where those it inserted or updated are
  /// now, read on a reader connection (after the commit, so possibly after later ones too);
  /// `nil` when they could not be read.
  ///
  /// The read blocks the queue of the observations, which keeps the reads in the order of the
  /// commits: a row's last position read is never older than one read before it.
  private func describe(_ rows: RecordedMessageRows) -> MessageRowChanges? {
    guard case .described(let written, let deleted) = rows else { return nil }
    var changes = MessageRowChanges()
    changes.changed.formUnion(written)
    changes.changed.formUnion(deleted)
    guard !written.isEmpty else { return changes }
    let ids = Array(Set(written))
    do {
      changes.positions = try writer.read { db in
        var positions: [Int64: MessagePosition] = [:]
        positions.reserveCapacity(ids.count)
        for start in stride(from: 0, to: ids.count, by: 500) {
          let chunk = ids[start..<min(start + 500, ids.count)]
          // A row removed for good is in no list (``MailDatabase/page``).
          let rows = try Row.fetchCursor(
            db,
            sql: """
              SELECT id, mailboxId, receivedDate FROM message
              WHERE isRemoved = 0 AND id IN (\(Array(repeating: "?", count: chunk.count)
                .joined(separator: ", ")))
              """,
            arguments: StatementArguments(Array(chunk)))
          while let row = try rows.next() {
            let id: Int64 = row[0]
            positions[id] = MessagePosition(
              mailbox: row[1], key: MessageKey(date: row[2], id: id))
          }
        }
        return positions
      }
    } catch {
      return nil
    }
    return changes
  }
}

/// What one committed transaction changed, as the observations are told it.
struct StoreChange: Sendable {
  /// The tables changed (and of those only updated, the columns).
  var events: [DatabaseEventKind]
  /// The rows of `message` the transaction changed, and where they are now; `nil` when not
  /// known (too many rows, no observation that asks, or a failed read): every row may have
  /// changed.
  var messageRows: MessageRowChanges?
}

/// The rows of `message` one or more committed transactions inserted, updated or deleted.
struct MessageRowChanges: Sendable {
  /// Every row changed, by identifier.
  var changed: Set<Int64> = []
  /// Where each changed row that a list can show (not removed for good) is, read after the
  /// commit: a changed row missing here is deleted, or removed for good.
  var positions: [Int64: MessagePosition] = [:]

  /// Adds the changes of a later commit: where a row is, is the later one's.
  mutating func formUnion(_ later: MessageRowChanges) {
    for id in later.changed where !later.positions.keys.contains(id) {
      positions.removeValue(forKey: id)
    }
    changed.formUnion(later.changed)
    positions.merge(later.positions) { _, later in later }
  }
}

/// A position in the message lists' order: received date (in milliseconds, as stored), then
/// identifier. Lists show the greatest first.
struct MessageKey: Comparable, Hashable, Sendable {
  var date: Int64
  var id: Int64

  init(date: Int64, id: Int64) {
    self.date = date
    self.id = id
  }

  init(_ cursor: MessageCursor) {
    self.init(date: cursor.receivedDate, id: cursor.id)
  }

  static func < (lhs: MessageKey, rhs: MessageKey) -> Bool {
    lhs.date != rhs.date ? lhs.date < rhs.date : lhs.id < rhs.id
  }
}

/// Where a row of `message` is: its mailbox and its place in the lists' order.
struct MessagePosition: Hashable, Sendable {
  var mailbox: Int64
  var key: MessageKey
}

/// The rows of `message` a value read from the store depends on, which a change of `message`
/// must touch to alter it: the rows of a mailbox in a range of the lists' order, and the rows
/// the value read, by identifier (a row that leaves the range is known after the commit only by
/// its identifier).
///
/// It is the whole of what the value reads of `message`: every row that can enter the value is
/// in `mailbox`, not removed for good, and in the range; every row in the value is in `rows`.
struct MessageRowInterest: Sendable {
  var mailbox: Int64
  /// The range's rows sort before this one (exclusive); `nil`: no bound.
  var before: MessageKey?
  /// The range's rows sort at or after this one (inclusive); `nil`: no bound.
  var notBefore: MessageKey?
  /// Every row the value read.
  var rows: Set<Int64>

  /// Whether `changes` can alter the value: they changed a row it read, or a row is now in its
  /// range (it entered it, or changed there).
  func isAltered(by changes: MessageRowChanges) -> Bool {
    let touched =
      changes.changed.count <= rows.count
      ? changes.changed.contains(where: rows.contains)
      : rows.contains(where: changes.changed.contains)
    if touched { return true }
    return changes.positions.values.contains { position in
      position.mailbox == mailbox && (before.map { position.key < $0 } ?? true)
        && (notBefore.map { position.key >= $0 } ?? true)
    }
  }
}

/// What the recorder knows of the rows of `message` one transaction changed.
enum RecordedMessageRows: Sendable {
  /// These rows, inserted or updated, and deleted (a row may be in both).
  case described(written: [Int64], deleted: [Int64])
  /// More rows than the recorder notes.
  case undescribed
}

/// What one committed transaction changed, as the recorder saw it.
struct CommittedTransaction: Sendable {
  var events: [DatabaseEventKind]
  /// `nil` when the transaction changed no row of `message`.
  var messageRows: RecordedMessageRows?
}

/// The transaction observer of the store's observations: notes what each transaction changes
/// and reports it once it is committed.
///
/// GRDB calls it on the writing connection's queue only, one call at a time, which is what makes
/// its unguarded state safe. It runs for every row a write changes, so it only appends.
private final class ChangeRecorder: TransactionObserver, @unchecked Sendable {
  /// How the statements of the transaction announced they change a table (by lowercased name).
  private enum Announced {
    /// Rows inserted or deleted: the whole table.
    case rows
    /// Rows updated in these columns only.
    case columns(Set<String>)
  }

  private let committed: @Sendable (CommittedTransaction) -> Void
  private let messageRowLimit: Int
  private var announced: [String: Announced] = [:]
  /// The tables (by lowercased name) where a row changed in the transaction.
  private var touched: Set<String> = []
  /// The table of the previous change, as reported: most changes follow one of the same table.
  private var lastTouched: String?
  /// Whether ``lastTouched`` is `message`.
  private var lastIsMessage = false
  /// The rows of `message` inserted or updated, and deleted, while there are no more than
  /// `messageRowLimit` of them.
  private var messageWritten: [Int64] = []
  private var messageDeleted: [Int64] = []
  /// Whether the transaction changed more rows of `message` than `messageRowLimit`.
  private var messageRowsOverflow = false

  init(messageRowLimit: Int, committed: @escaping @Sendable (CommittedTransaction) -> Void) {
    self.messageRowLimit = messageRowLimit
    self.committed = committed
  }

  func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
    let table = eventKind.tableName.lowercased()
    switch (eventKind, announced[table]) {
    case (_, .rows?):
      break
    case (.update(_, let columns), .columns(let known)?):
      if !columns.isSubset(of: known) { announced[table] = .columns(known.union(columns)) }
    case (.update(_, let columns), nil):
      announced[table] = .columns(columns)
    default:
      announced[table] = .rows
    }
    return true
  }

  func databaseDidChange(with event: DatabaseEvent) {
    let table = event.tableName
    if table != lastTouched {
      let name = table.lowercased()
      touched.insert(name)
      lastTouched = table
      lastIsMessage = name == "message"
    }
    guard lastIsMessage, !messageRowsOverflow else { return }
    if messageWritten.count + messageDeleted.count == messageRowLimit {
      messageRowsOverflow = true
      messageWritten.removeAll(keepingCapacity: true)
      messageDeleted.removeAll(keepingCapacity: true)
    } else if event.kind == .delete {
      messageDeleted.append(event.rowID)
    } else {
      messageWritten.append(event.rowID)
    }
  }

  func databaseDidCommit(_ db: Database) {
    defer { reset() }
    guard !touched.isEmpty else { return }
    // A table changed without an announcement (none is expected) counts as changed throughout.
    let events = touched.map { table -> DatabaseEventKind in
      if case .columns(let columns)? = announced[table] {
        return .update(tableName: table, columnNames: columns)
      }
      return .insert(tableName: table)
    }
    var messageRows: RecordedMessageRows?
    if touched.contains("message") {
      messageRows =
        messageRowsOverflow
        ? .undescribed : .described(written: messageWritten, deleted: messageDeleted)
    }
    committed(CommittedTransaction(events: events, messageRows: messageRows))
  }

  func databaseDidRollback(_ db: Database) {
    reset()
  }

  private func reset() {
    announced.removeAll(keepingCapacity: true)
    touched.removeAll(keepingCapacity: true)
    lastTouched = nil
    lastIsMessage = false
    messageWritten.removeAll(keepingCapacity: true)
    messageDeleted.removeAll(keepingCapacity: true)
    messageRowsOverflow = false
  }
}

/// The values of one observation of the store (``MailDatabase/observe(scheduling:_:)``): the
/// current value, then a new one after each committed write that changes what it reads.
///
/// Each iterator starts an observation of its own, which ends when the iterator is released or
/// the task reading it is cancelled. Only the newest unread value is kept, and a value equal to
/// the one before is not emitted.
struct StoreObservation<Element: Equatable & Sendable>: AsyncSequence, Sendable {
  let database: MailDatabase
  let scheduler: any ValueObservationScheduler
  /// Whether each fetch also says which rows of `message` its value depends on.
  let narrows: Bool
  /// Fetches the value, and the rows of `message` it depends on when it can tell them (`nil`:
  /// every change of `message` in its region may alter it).
  let fetch: @Sendable (Database) throws -> (Element, MessageRowInterest?)

  func makeAsyncIterator() -> Iterator {
    let (stream, continuation) = AsyncThrowingStream.makeStream(
      of: Element.self, bufferingPolicy: .bufferingNewest(1))
    let subscription = Subscription(
      database: database, scheduler: scheduler, narrows: narrows, fetch: fetch,
      continuation: continuation)
    continuation.onTermination = { _ in subscription.cancel() }
    subscription.start()
    return Iterator(base: stream.makeAsyncIterator(), subscription: subscription)
  }

  struct Iterator: AsyncIteratorProtocol {
    var base: AsyncThrowingStream<Element, any Error>.AsyncIterator
    /// Ends the observation when the iterator is released.
    let subscription: Subscription.Holder

    init(base: AsyncThrowingStream<Element, any Error>.AsyncIterator, subscription: Subscription) {
      self.base = base
      self.subscription = Subscription.Holder(subscription)
    }

    mutating func next() async throws -> Element? {
      try await base.next()
    }
  }

  /// One running observation: its region, its fetches and what it delivered.
  final class Subscription: Sendable {
    /// Ends the subscription when released.
    final class Holder: Sendable {
      let subscription: Subscription
      init(_ subscription: Subscription) { self.subscription = subscription }
      deinit { subscription.cancel() }
    }

    /// A fetch and the delivery of its value form one step: the next fetch starts only once
    /// the value before it has been handed to the scheduler, so values reach the scheduler in
    /// the order of their fetches.
    private enum Phase {
      /// No fetch or delivery under way.
      case idle
      /// A fetch, or the delivery of its value, is under way.
      case fetching
      /// The same, and a write committed meanwhile changed what the observation reads.
      case fetchingAndNeedsFetch
    }

    private struct State {
      var phase = Phase.fetching
      /// What the first fetch read; `nil` until it ran, and then every change counts.
      var region: DatabaseRegion?
      /// The rows of `message` the last fetch's value depends on; `nil` when not known, and
      /// then every change of `message` in the region counts.
      var interest: MessageRowInterest?
      /// The changes of `message` rows committed while a fetch is under way, to compare with
      /// the rows its value depends on once it ended.
      var pendingRows: MessageRowChanges?
      var last: Element?
      var id: Int?
      var isCancelled = false
    }

    private let database: MailDatabase
    private let scheduler: any ValueObservationScheduler
    private let narrows: Bool
    private let fetch: @Sendable (Database) throws -> (Element, MessageRowInterest?)
    private let continuation: AsyncThrowingStream<Element, any Error>.Continuation
    private let state = Mutex(State())

    init(
      database: MailDatabase, scheduler: any ValueObservationScheduler, narrows: Bool,
      fetch: @escaping @Sendable (Database) throws -> (Element, MessageRowInterest?),
      continuation: AsyncThrowingStream<Element, any Error>.Continuation
    ) {
      self.database = database
      self.scheduler = scheduler
      self.narrows = narrows
      self.fetch = fetch
      self.continuation = continuation
    }

    /// Follows the writes, then fetches the first value: a write committed before the fetch
    /// is in it, and every later one makes another fetch.
    func start() {
      let id = database.observations.add(narrows: narrows) { [weak self] change in
        self?.changed(change)
      }
      let cancelled = state.withLock { state in
        state.id = id
        return state.isCancelled
      }
      if cancelled {
        database.observations.remove(id)
        return
      }
      fetchNow()
    }

    func cancel() {
      let id: Int?? = state.withLock { state in
        guard !state.isCancelled else { return nil }
        state.isCancelled = true
        return .some(state.id)
      }
      guard let id else { return }
      if let id { database.observations.remove(id) }
      continuation.finish()
    }

    /// A committed write made `change`: fetches again if it can alter what the observation
    /// reads, once the fetch under way (if any) has ended.
    ///
    /// A change of other tables counts when it touches the region. A change of `message` rows
    /// that the observation can narrow (its last value said which rows it depends on, and the
    /// change says which rows changed) counts only when it alters those rows; while a fetch is
    /// under way, whose value may depend on other rows, it is kept and compared with that
    /// value's rows once the fetch ended. When in doubt, it counts.
    private func changed(_ change: StoreChange) {
      let start = state.withLock { state -> Bool? in
        if state.isCancelled { return nil }
        if let region = state.region {
          var narrowed: MessageRowChanges?
          var counts = false
          for event in change.events where region.isModified(byEventsOfKind: event) {
            if event.tableName == "message", let rows = change.messageRows,
              state.interest != nil
            {
              narrowed = rows
            } else {
              counts = true
              break
            }
          }
          if !counts {
            guard let rows = narrowed else { return nil }
            switch state.phase {
            case .idle:
              guard let interest = state.interest, interest.isAltered(by: rows) else {
                return nil
              }
            case .fetching:
              if state.pendingRows == nil {
                state.pendingRows = rows
              } else {
                state.pendingRows?.formUnion(rows)
              }
              return nil
            case .fetchingAndNeedsFetch:
              return nil
            }
          }
        }
        switch state.phase {
        case .idle:
          state.phase = .fetching
          return true
        case .fetching, .fetchingAndNeedsFetch:
          state.phase = .fetchingAndNeedsFetch
          state.pendingRows = nil
          return false
        }
      }
      switch start {
      case true?: fetchNow()
      case false?: database.observationTestHook.withLock { $0 }?(.fetchDeferred)
      case nil: break
      }
    }

    private func fetchNow() {
      database.observations.read { [self] result in
        finish(result.flatMap { db in Result { try run(db) } })
      }
    }

    /// Fetches the value, recording the region the fetch reads the first time (and, in a debug
    /// build, checking every time that it reads the same one).
    private func run(_ db: Database) throws -> (Element, MessageRowInterest?) {
      let recorded = state.withLock { $0.region }
      let fetched: (Element, MessageRowInterest?)
      if recorded == nil || StoreObservations.checksRegions {
        let region: DatabaseRegion
        (fetched, region) = try StoreObservations.fetchRecordingRegion(db, fetch)
        if let recorded {
          assert(
            recorded == region,
            "an observation read \(region) after \(recorded): its region must not change")
        } else {
          state.withLock { $0.region = region }
          database.startedTracking(region)
        }
      } else {
        fetched = try fetch(db)
      }
      database.fetchTestHook.withLock { $0 }?(fetched.0)
      return fetched
    }

    /// Hands the value of a fetch to the scheduler, then starts the next fetch if a write
    /// committed meanwhile. The phase stays `fetching` until the value is handed over: a
    /// commit that comes in between only asks for another fetch, which starts here, after.
    /// So values reach the scheduler one at a time, in the order of the fetches, and each
    /// scheduler the store is given (``ValueObservationScheduler/task`` in the app, one that
    /// runs the action at once in tests) keeps that order. No lock is held while scheduling.
    /// The action that yields a value never calls back into the observation. The one that ends
    /// the stream with an error does: `finish(throwing:)` calls the stream's termination
    /// handler, which calls ``cancel()``; that returns at once, the subscription being marked
    /// cancelled already. So a scheduler that runs either at once can neither deadlock nor
    /// re-enter the observation's work.
    ///
    /// The changes of `message` rows kept while the fetch ran are compared with the rows its
    /// value depends on: the fetch may have read before some of them committed.
    private func finish(_ result: Result<(Element, MessageRowInterest?), any Error>) {
      let value: Element
      let interest: MessageRowInterest?
      switch result {
      case .success(let fetched):
        (value, interest) = fetched
      case .failure(let error):
        let ended = state.withLock { state -> Int?? in
          guard !state.isCancelled else { return nil }
          state.isCancelled = true
          return .some(state.id)
        }
        guard let ended else { return }
        if let id = ended { database.observations.remove(id) }
        // Through the scheduler, after the values handed to it before.
        let continuation = continuation
        scheduler.schedule { continuation.finish(throwing: error) }
        return
      }
      let deliver = state.withLock { state -> Bool in
        guard !state.isCancelled, state.last != value else { return false }
        state.last = value
        return true
      }
      if deliver {
        database.observationTestHook.withLock { $0 }?(.delivering(value))
        let continuation = continuation
        scheduler.schedule { continuation.yield(value) }
      }
      let again = state.withLock { state -> Bool in
        guard !state.isCancelled else { return false }
        state.interest = interest
        let pending = state.pendingRows
        state.pendingRows = nil
        if state.phase == .fetchingAndNeedsFetch
          || pending.map({ rows in interest.map { $0.isAltered(by: rows) } ?? true }) == true
        {
          state.phase = .fetching
          return true
        }
        state.phase = .idle
        return false
      }
      if again { fetchNow() }
    }
  }
}

/// What an observation of the store does, as told to ``MailDatabase/observationTestHook``.
enum ObservationTestEvent: Sendable {
  /// A fetch ended with this value, which is about to be handed to the scheduler.
  case delivering(any Sendable)
  /// A committed write asked for a fetch while one, or the delivery of its value, was under
  /// way: the fetch starts once that delivery is done.
  case fetchDeferred
}

extension StoreObservations {
  /// Whether each fetch of an observation checks it reads the region its first one read.
  #if DEBUG
    static let checksRegions = true
  #else
    static let checksRegions = false
  #endif

  /// Runs `fetch`, and returns its value with the region its statements read (all of the
  /// database if one of them cannot be read again).
  static func fetchRecordingRegion<Value>(
    _ db: Database, _ fetch: (Database) throws -> Value
  ) throws -> (Value, DatabaseRegion) {
    let statements = TracedStatements()
    db.trace(options: .statement) { event in
      if case .statement(let statement) = event { statements.sql.append(statement.sql) }
    }
    let value: Value
    do {
      defer { db.trace(options: []) }
      value = try fetch(db)
    }
    var region = DatabaseRegion()
    for sql in Set(statements.sql) {
      guard let statement = try? db.makeStatement(sql: sql) else {
        return (value, .fullDatabase)
      }
      region.formUnion(statement.databaseRegion)
    }
    return (value, region)
  }
}

/// The statements a fetch ran (``StoreObservations/fetchRecordingRegion(_:_:)``).
private final class TracedStatements {
  var sql: [String] = []
}

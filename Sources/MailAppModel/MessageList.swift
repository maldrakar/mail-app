import Foundation
import MailContent
import MailModel
import MailStore
import MailTrace
import Observation

/// The messages of one mailbox, newest first, read from the store a page at a time and kept up
/// to date as sync writes.
///
/// ## Pages and updates
/// The list never reads a whole mailbox: it starts with one page (``defaultPageSize``
/// messages), and ``loadMore()`` adds the next one when the view reaches the end. Each page is
/// a live query of the store (an observation, fetched on the store's threads, never on the main
/// actor) that covers a fixed range of the list's order (received date, then identifier):
/// from where the page before it ends, to the oldest message the page showed once the mailbox
/// held more than the page (until then, the last page is open at the mailbox's end). Ranges
/// follow each other without gap or overlap, so whatever sync writes lands in
/// exactly one page: new mail at the top grows the first page (which, once its range holds
/// more than a page, asks for its whole range instead, in one step) instead of pushing
/// messages out of the list, and a message removed on the server leaves its page.
///
/// A page's query runs again, away from the main actor, only after a write that can change
/// what it shows (a row it read changed, or a row of the mailbox now sorts in its range; for
/// a large write, or one to the mailboxes themselves, every page's query runs again); only a
/// page whose rows changed hands them over, and only then are ``messages`` updated, on the main
/// actor. When the page holds the same messages in the same order as before (a flag changed, or
/// a body was stored), only its rows that changed are replaced, in time linear in the page;
/// otherwise every page's rows are joined again, in time linear in the messages loaded.
///
/// ## Stored headers
/// Sync keeps encoded-words in charsets the built-in tables lack as written. Given additional
/// charsets, a page decodes them in its rows' subjects and first senders' names when the rows
/// arrive, away from the main actor and only in a bounded prefix of each
/// (``MailContent/StoredHeaderText``): ``messages`` hold the text as shown, and showing a row
/// decodes nothing.
///
/// ## Selection
/// The selection is a set of messages' identifiers, which the store never reuses: it stays as
/// it is whatever the list's updates do, and each message keeps its identity (and so its row)
/// when mail arrives above it.
@MainActor
@Observable
public final class MessageList {
  /// How many messages a page holds.
  public static let defaultPageSize = 200

  /// The mailbox whose messages these are.
  public let mailbox: Mailbox
  /// The messages loaded so far, newest first, each once.
  public private(set) var messages: [Message] = []
  /// The selected messages, by their identities: the ones the user's actions apply to.
  public var selectedIDs: Set<MessageID> = []

  /// The selected message when exactly one is selected (the one the reading view shows);
  /// setting it selects that message only, or none.
  public var selection: MessageID? {
    get { selectedIDs.count == 1 ? selectedIDs.first : nil }
    set { selectedIDs = newValue.map { [$0] } ?? [] }
  }

  /// The selected messages that are loaded, in the list's order.
  public var selectedMessages: [Message] {
    selectedIDs.isEmpty ? [] : messages.filter { selectedIDs.contains($0.id) }
  }
  /// Whether the first page is being read.
  public private(set) var isLoading = true
  /// Whether a page asked for by ``loadMore()`` is being read.
  public private(set) var isLoadingMore = false
  /// Whether the mailbox holds messages older than the ones loaded.
  public private(set) var hasMore = false
  /// Why the messages could not be read, if they could not.
  public private(set) var failure: String?

  /// One page: a range of the list's order and the rows the store holds in it.
  private struct Page {
    /// The page holds messages older than this; `nil` for the first page.
    var start: MessageCursor?
    /// The oldest message the page holds (inclusive), once fixed; `nil` while the page is the
    /// mailbox's end.
    var end: Key?
    /// Where the next page starts: just after ``end``.
    var next: MessageCursor?
    /// Whether the page's query asks for its whole range (down to ``next``) rather than for a
    /// page of rows: from when its range held more than a page.
    var readsRange = false
    /// The rows in the page's range, newest first.
    var rows: [Message] = []
    /// Whether the store holds messages older than the page's range.
    var hasOlder = false
    /// Whether the query delivered its first value.
    var isLoaded = false
    /// Tells the query's current values from those of a query it replaced.
    var generation = 0
  }

  /// A position in the list's order: newer messages sort after older ones.
  struct Key: Comparable {
    var date: Date
    var id: Int64

    init(_ message: Message) {
      date = message.header.receivedDate
      id = message.id.rawValue
    }

    static func < (lhs: Key, rhs: Key) -> Bool {
      lhs.date != rhs.date ? lhs.date < rhs.date : lhs.id < rhs.id
    }
  }

  @ObservationIgnored private let database: MailDatabase
  @ObservationIgnored private let pageSize: Int
  @ObservationIgnored private let additionalCharsets: (any CharsetDecoder)?
  @ObservationIgnored private let tracer: any Tracer
  @ObservationIgnored private var pages: [Page] = []
  /// Each page's `list.page` interval, from the start of its query to its first value; `nil`
  /// when it has none open.
  @ObservationIgnored private var pageIntervals: [TraceInterval?] = []
  @ObservationIgnored private var tasks: [Task<Void, Never>?] = []
  @ObservationIgnored private var generations = 0
  /// How many times each page's query was started (restarts included). For tests.
  @ObservationIgnored private(set) var queryStarts: [Int] = []
  /// How many times ``messages`` was rebuilt from every page's rows. For tests and
  /// measurements.
  @ObservationIgnored private(set) var rebuilds = 0
  /// How many times rows of one page were replaced in ``messages`` in place. For tests and
  /// measurements.
  @ObservationIgnored private(set) var pageUpdates = 0
  /// Whether ``messages`` holds every page's rows, each page's after the ones before it, with no
  /// message in two pages: as the last rebuild left it, since an update in place changes no
  /// page's messages.
  @ObservationIgnored private var showsEveryRow = false

  init(
    database: MailDatabase, mailbox: Mailbox, pageSize: Int = MessageList.defaultPageSize,
    additionalCharsets: (any CharsetDecoder)? = nil, tracer: any Tracer = NoTracer()
  ) {
    self.database = database
    self.mailbox = mailbox
    self.pageSize = max(pageSize, 1)
    self.additionalCharsets = additionalCharsets
    self.tracer = tracer
    addPage(start: nil)
  }

  isolated deinit {
    close()
  }

  /// Reads the next page, when there is one and no page is being read. The view calls it when
  /// it shows the last message.
  public func loadMore() {
    guard failure == nil, let last = pages.last, last.isLoaded, last.hasOlder, let next = last.next
    else {
      return
    }
    isLoadingMore = true
    addPage(start: next)
  }

  /// After a failed read (``failure``), reads every loaded page again and follows the store
  /// again; the messages shown stay until the pages answer. Does nothing otherwise.
  public func retry() {
    guard failure != nil else { return }
    failure = nil
    isLoading = !(pages.first?.isLoaded ?? false)
    isLoadingMore = pages.count > 1 && pages.last?.isLoaded == false
    for index in pages.indices { observe(page: index) }
  }

  /// Stops following the store. The list stays as it is.
  func close() {
    for task in tasks { task?.cancel() }
    tasks = Array(repeating: nil, count: tasks.count)
    for index in pageIntervals.indices { endPageInterval(index) }
  }

  private func addPage(start: MessageCursor?) {
    pages.append(Page(start: start))
    tasks.append(nil)
    queryStarts.append(0)
    pageIntervals.append(nil)
    observe(page: pages.count - 1)
  }

  /// Ends the `list.page` interval of a page, if one is open.
  private func endPageInterval(_ index: Int) {
    guard let interval = pageIntervals[index] else { return }
    pageIntervals[index] = nil
    tracer.end(interval, value: index)
  }

  /// Starts (or restarts) the query of a page: a page of rows, or the page's whole range.
  private func observe(page index: Int) {
    // A restarted query ends the interval of the one it replaces.
    endPageInterval(index)
    pageIntervals[index] = tracer.begin(.listPage, value: index)
    generations += 1
    let generation = generations
    pages[index].generation = generation
    queryStarts[index] += 1
    let page = pages[index]
    if page.readsRange, let next = page.next {
      follow(
        database.observeMessages(in: mailbox.id, after: page.start, through: next),
        page: index, generation: generation)
    } else {
      follow(
        database.observeMessages(in: mailbox.id, after: page.start, limit: pageSize),
        page: index, generation: generation)
    }
  }

  /// Hands the values of a page's query to the page.
  private func follow(
    _ values: some AsyncSequence<MessagePage, any Error> & Sendable, page index: Int,
    generation: Int
  ) {
    tasks[index]?.cancel()
    let additionalCharsets = additionalCharsets
    let tracer = tracer
    tasks[index] = Task { [weak self] in
      do {
        for try await value in values {
          var value = value
          if let additionalCharsets {
            value = await Self.decodingStoredHeaders(
              value, additionalCharsets: additionalCharsets, tracer: tracer)
          }
          self?.received(value, page: index, generation: generation)
        }
      } catch is CancellationError {
      } catch {
        self?.failed(error, page: index, generation: generation)
      }
    }
  }

  private func received(_ value: MessagePage, page index: Int, generation: Int) {
    guard pages.indices.contains(index), pages[index].generation == generation else { return }
    var page = pages[index]
    var rows = value.messages
    // A page still open at the mailbox's end that holds more than it asks for: its range ends
    // from now on at the oldest message it showed (or, before it showed any, at the oldest it
    // holds now), so that mail sorting above its rows grows it rather than pushing them out.
    if page.end == nil, value.nextCursor != nil, let last = page.rows.last ?? rows.last {
      page.end = Key(last)
      page.next = MessageCursor(after: last)
    }
    if page.readsRange {
      // The query asks for the range itself: its rows are the range's, all of them.
      page.hasOlder = value.nextCursor != nil
    } else if let end = page.end {
      let inRange = rows.prefix { Key($0) >= end }
      // The query reached past the range, or the mailbox's end, or the range's last message:
      // the range is complete. Otherwise it holds more than a page (new mail): the page asks
      // for its whole range from now on, and shows what it showed until those rows arrive, so
      // that no message leaves the list meanwhile.
      let complete =
        inRange.count < rows.count || value.nextCursor == nil
        || inRange.last.map { Key($0) == end } == true
      guard complete else {
        page.readsRange = true
        pages[index] = page
        observe(page: index)
        return
      }
      // Rows past the range are older than it (compared before `rows` is cut to the range).
      page.hasOlder = value.nextCursor != nil || inRange.count < rows.count
      rows = Array(inRange)
    } else {
      page.hasOlder = false
    }
    let shown = page.rows
    page.rows = rows
    page.isLoaded = true
    pages[index] = page
    if index == 0 { isLoading = false }
    if index == pages.count - 1 { isLoadingMore = false }
    show(page: index, replacing: shown)
    // The page's first value of this query is shown.
    endPageInterval(index)
  }

  private func failed(_ error: any Error, page index: Int, generation: Int) {
    guard pages.indices.contains(index), pages[index].generation == generation else { return }
    failure = "The messages could not be read. \(AddAccountFailure(storing: error).message)"
    isLoading = false
    isLoadingMore = false
    close()
  }

  /// `page` with the encoded-words sync kept in its rows' subjects and first senders' names
  /// decoded, in a bounded prefix of each; on the global executor, not the main actor. Marked
  /// as `list.decode`, with the number of rows.
  @concurrent nonisolated private static func decodingStoredHeaders(
    _ page: MessagePage, additionalCharsets: any CharsetDecoder, tracer: any Tracer
  ) async -> MessagePage {
    let rows = page.messages.count
    let traced = tracer.begin(.listDecode, value: rows)
    defer { tracer.end(traced, value: rows) }
    var page = page
    for index in page.messages.indices {
      var header = page.messages[index].header
      header.subject = header.subject.map {
        StoredHeaderText.decode(
          $0, additionalCharsets: additionalCharsets, limit: StoredHeaderText.subjectLimit)
      }
      if let name = header.from.first?.name {
        header.from[0].name = StoredHeaderText.decode(
          name, additionalCharsets: additionalCharsets, limit: StoredHeaderText.nameLimit)
      }
      page.messages[index].header = header
    }
    return page
  }

  /// Shows the new rows of a page, which replace `shown`. When they are the same messages in
  /// the same order and ``messages`` holds every page's rows (``showsEveryRow``), the page's
  /// rows are at a known place in it, after the rows of the pages before it: only the rows that
  /// changed are replaced there, in one change of ``messages``, so the work grows with the page,
  /// not with the list. Otherwise every page is joined again (``rebuild()``). Either way
  /// ``messages`` ends as the join of every page's rows.
  ///
  /// Marked as `list.update`, from the start (the comparison of the rows included) to the update
  /// in place, or to the rebuild, which `list.rebuild` marks after it: its value is the number of
  /// the page's rows at the begin, and of the rows replaced in place at the end (none when the
  /// list is rebuilt).
  private func show(page index: Int, replacing shown: [Message]) {
    let rows = pages[index].rows
    let traced = tracer.begin(.listUpdate, value: rows.count)
    var changed: [Int] = []
    var inPlace = showsEveryRow && rows.count == shown.count
    if inPlace {
      for row in rows.indices {
        guard rows[row].id == shown[row].id else {
          inPlace = false
          break
        }
        if rows[row] != shown[row] { changed.append(row) }
      }
    }
    let offset = pages[..<index].reduce(0) { $0 + $1.rows.count }
    // The rows replaced are where the page's rows are, which the join guarantees; checked at
    // both ends all the same, at no cost that grows.
    if inPlace, !rows.isEmpty,
      offset + rows.count > messages.count || messages[offset].id != rows[0].id
        || messages[offset + rows.count - 1].id != rows[rows.count - 1].id
    {
      inPlace = false
    }
    guard inPlace else {
      tracer.end(traced, value: 0)
      rebuild()
      return
    }
    if !changed.isEmpty {
      pageUpdates += 1
      Self.replace(&messages, at: offset, with: rows, changed)
    }
    showHasMore()
    tracer.end(traced, value: changed.count)
  }

  /// Replaces `changed` rows of `rows`, which `messages` holds from `offset` on.
  private static func replace(
    _ messages: inout [Message], at offset: Int, with rows: [Message], _ changed: [Int]
  ) {
    for row in changed { messages[offset + row] = rows[row] }
  }

  /// Joins the pages into ``messages``, each message once (a message whose date changed can
  /// be in two pages for a moment).
  private func rebuild() {
    rebuilds += 1
    let count = pages.reduce(0) { $0 + $1.rows.count }
    // `list.rebuild`: its value is the number of rows joined at the begin, of messages shown at
    // the end.
    let traced = tracer.begin(.listRebuild, value: count)
    var seen = Set<MessageID>()
    var joined: [Message] = []
    joined.reserveCapacity(count)
    for page in pages {
      for message in page.rows where seen.insert(message.id).inserted {
        joined.append(message)
      }
    }
    showsEveryRow = joined.count == count
    if joined != messages { messages = joined }
    showHasMore()
    tracer.end(traced, value: messages.count)
  }

  private func showHasMore() {
    let more = pages.last.map { $0.next != nil && $0.hasOlder } ?? false
    if hasMore != more { hasMore = more }
  }

  // MARK: Showing a message in the list

  /// Who sent a message: the first sender's name, or its address; cleaned and bounded as the
  /// reading view shows them (``ReadingMessage/displayText(_:)``: one line that cannot
  /// reorder or hide the text around it; a name cut to 200 characters, an address to 400).
  /// A long header is read only as far as the row shows (``ReadingMessage/displayLine(_:limit:)``).
  public static func sender(of message: Message) -> String {
    guard let first = message.header.from.first else { return "(no sender)" }
    let name = ReadingMessage.displayLine(first.name ?? "", limit: 200)
    if !name.isEmpty { return name }
    let address = ReadingMessage.displayLine(first.address, limit: 400)
    return address.isEmpty ? "(no sender)" : address
  }

  /// A message's subject, or "(no subject)"; cleaned and bounded as the reading view shows it
  /// (one line, cut to 1,000 characters), read only as far as the row shows.
  public static func subject(of message: Message) -> String {
    let subject = ReadingMessage.displayLine(message.header.subject ?? "")
    return subject.isEmpty ? "(no subject)" : subject
  }

  /// Whether a message is unread (it lacks the seen flag).
  public static func isUnread(_ message: Message) -> Bool {
    !message.header.flags.contains(.seen)
  }

  /// Whether a message is flagged.
  public static func isFlagged(_ message: Message) -> Bool {
    message.header.flags.contains(.flagged)
  }

  /// A loaded message by its identity.
  func message(_ id: MessageID) -> Message? {
    messages.first { $0.id == id }
  }
}

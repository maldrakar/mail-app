import Foundation
import MailContent
import MailEngine
import MailModel
import MailStore
import MailSync
import MailTrace
import Observation

/// The reading view's state: the selected message, read through the engine (0021) with its
/// body fetched on demand when it is not on this Mac, its remote images as the user set for its
/// sender (0009), and its attachments opened or saved.
///
/// Reading changes nothing on the message: no flag, here or on the server. Opening a message
/// marks it read, which ``AppModel/selectMessages(_:)`` does as an action of its own.
///
/// Every read runs away from the main actor (the engine parses and sanitises off its actor, on
/// the store's open connection, and the document is built off the main actor too), and only
/// the read of the message shown last may change ``state``: selecting another message while one
/// loads cancels that read, and a result, a failure or progress that arrives anyway is dropped;
/// so is the outcome of a change to a sender's setting that ends after another message was
/// selected. A temporary copy or a save of an attachment is not part of the state: its result
/// goes to the action that asked for it. Writing an attachment runs on threads of its own
/// (``FileWorkExecutor``), never on the concurrency pool.
@MainActor
@Observable
public final class MessageReader {
  /// What the reading view shows.
  public enum State: Sendable {
    /// No message is selected.
    case empty
    /// The message is being read; with `progress` while its body is downloaded.
    case loading(MessageID, progress: BodyProgress?)
    /// The message, read.
    case loaded(ReadingMessage)
    /// The message could not be read; ``retry()`` tries again.
    case failed(MessageID, ReadingFailure)
  }

  /// What the reading view shows.
  public private(set) var state = State.empty
  /// Why the last change of a sender's remote-image setting failed, if it did.
  public private(set) var settingFailure: String?
  /// Why opening or saving an attachment failed, until dismissed: an alert over the main
  /// window, which the Message menu counts (``AppModel/presentsOverMainWindow``).
  public private(set) var attachmentFailure: AttachmentFailure?
  /// How many reads have not ended yet, stale ones included. For tests.
  private(set) var readsUnderWay = 0
  /// How many progress reports have arrived, stale ones included. For tests.
  private(set) var progressReports = 0
  /// How many changes of a sender's setting have ended, stale ones included. For tests.
  private(set) var settingChangesEnded = 0

  /// The engine on the open store; set by ``AppModel`` once it is open.
  @ObservationIgnored var engine: ReadingEngine?
  @ObservationIgnored let copies: AttachmentCopies
  @ObservationIgnored private var task: Task<Void, Never>?
  /// Tells the current read from the ones it replaced.
  @ObservationIgnored private var generation = 0
  /// The message shown, or being read, and how its remote images were chosen.
  @ObservationIgnored private var current: (id: MessageID, images: RemoteImageChoice)?
  @ObservationIgnored private let tracer: any Tracer
  /// The `message.open` interval of the last read, until its document is rendered
  /// (``rendered(_:)``) or not shown (``documentNotShown(_:)``), the read fails, shows no
  /// document or the document already shown, or another read replaces it; and
  /// whether its document is loaded (so that only its rendering ends it).
  @ObservationIgnored private var opening: (interval: TraceInterval, isLoaded: Bool)?

  /// How a `message.open` interval ends: its end value.
  enum OpenEnd: Int {
    /// The document was rendered.
    case rendered = 0
    /// The read failed, or the message has no document to show.
    case failedOrEmpty = 1
    /// Another read (or showing nothing) replaced it.
    case replaced = 2
    /// The read gave the document already shown (``DocumentIdentity``): the same message read
    /// again with the same remote-image choice, which the reading view does not load again.
    case alreadyShown = 3
  }

  init(copies: AttachmentCopies, tracer: any Tracer = NoTracer()) {
    self.copies = copies
    self.tracer = tracer
  }

  isolated deinit {
    task?.cancel()
    endOpening(.replaced)
  }

  /// The message shown or being read, if any.
  public var messageID: MessageID? { current?.id }

  /// The loaded message, if one is.
  public var message: ReadingMessage? {
    if case .loaded(let message) = state { message } else { nil }
  }

  /// Says that the web view has finished loading the document of `id`: the end of its
  /// `message.open` interval. Does nothing unless the last read, of `id`, has loaded and its
  /// interval is open: a document shown while a new read of the same message runs (remote
  /// images loaded once), or one rendered again, ends nothing.
  public func rendered(_ id: MessageID) {
    guard message?.id == id, opening?.isLoaded == true else { return }
    endOpening(.rendered)
  }

  /// Says that the document of `id` is not shown: the reading view has no web view for it (the
  /// content rules could not be compiled) or the web view failed to load it. Ends its
  /// `message.open` interval as failed, under the same conditions as ``rendered(_:)``.
  public func documentNotShown(_ id: MessageID) {
    guard message?.id == id, opening?.isLoaded == true else { return }
    endOpening(.failedOrEmpty)
  }

  /// Ends the `message.open` interval of the last read, if it is open.
  private func endOpening(_ end: OpenEnd) {
    guard let opening else { return }
    self.opening = nil
    tracer.end(opening.interval, value: end.rawValue)
  }

  /// Shows a message (or none), its remote images as the user set for its sender. Showing the
  /// message already shown keeps it as it is.
  public func show(_ id: MessageID?) {
    guard id != current?.id || id == nil else { return }
    read(id, images: .senderSetting, keepShowing: false)
  }

  /// Reads the message again after a failure.
  public func retry() {
    guard let current, case .failed = state else { return }
    read(current.id, images: current.images, keepShowing: false)
  }

  /// Shows the message again with its remote images loaded, this time only: the sender's
  /// setting stays as it is, and the next message from that sender has them blocked again.
  public func loadRemoteImagesOnce() {
    guard let message else { return }
    read(message.id, images: .allowed, keepShowing: true)
  }

  /// Loads remote images from the shown message's sender from now on, in every account, and
  /// shows the message again with them. Does nothing for a message without a single sender.
  public func alwaysLoadRemoteImages() async {
    await setSenderAllowsRemoteImages(true)
  }

  /// Stops loading remote images from the shown message's sender, and shows the message again
  /// without them.
  public func stopLoadingRemoteImages() async {
    await setSenderAllowsRemoteImages(false)
  }

  private func setSenderAllowsRemoteImages(_ allowed: Bool) async {
    guard let message, let sender = message.sender, let engine else { return }
    settingFailure = nil
    let failure: String?
    do {
      try await engine.setRemoteImagesAllowed(allowed, sender)
      failure = nil
    } catch {
      failure =
        "The setting for \(sender.address) could not be stored. "
        + AddAccountFailure(storing: error).message
    }
    settingChangesEnded += 1
    // Only while the same message is shown: another one was selected meanwhile otherwise, and
    // neither the failure nor a new read of this one belongs to it.
    guard current?.id == message.id else { return }
    if let failure {
      settingFailure = failure
      return
    }
    // Read again, now as the sender's setting says.
    read(message.id, images: .senderSetting, keepShowing: true)
  }

  /// Writes a temporary copy of an attachment of the shown message, for opening it in its
  /// default app, and returns its file: owner-only, in a folder of its own in the app's
  /// container, removed when the app quits or starts next. The caller opens it (and refuses
  /// types that run programs, ``AttachmentItem/opensInDefaultApp``).
  public func temporaryCopy(of item: AttachmentItem) async throws(AttachmentFailure) -> URL {
    guard let engine else { throw AttachmentFailure("The mail store is not open.") }
    do {
      return try await copies.copy(item, with: engine.saveAttachment)
    } catch let failure as AttachmentFailure {
      throw failure
    } catch {
      throw AttachmentFailure("\(item.name) could not be opened: \(error).")
    }
  }

  /// Saves an attachment of the shown message at `file`, chosen by the user in a save panel.
  /// `replacing` is what was at `file` when the user confirmed the panel (which then asked
  /// whether to replace it): a regular file noted then is replaced, if `file` still names it;
  /// nothing else at `file` is ever replaced.
  public func save(_ item: AttachmentItem, to file: URL, replacing: ConfirmedItem)
    async throws(AttachmentFailure)
  {
    guard let engine else { throw AttachmentFailure("The mail store is not open.") }
    try await AttachmentSaving.save(
      item, to: file, replacing: replacing, with: engine.saveAttachment)
  }

  /// Shows why opening or saving an attachment failed (``attachmentFailure``).
  public func attachmentFailed(_ failure: AttachmentFailure) {
    attachmentFailure = failure
  }

  /// Clears ``attachmentFailure``.
  public func dismissAttachmentFailure() {
    attachmentFailure = nil
  }

  /// Removes every temporary copy of an opened attachment (when the app quits).
  public func removeTemporaryCopies() {
    copies.removeAll()
  }

  /// What the view says while a body downloads: "Downloading the message: 1.2 MB of 3.4 MB".
  public static func progressText(_ progress: BodyProgress) -> String {
    let received = byteCount(progress.receivedBytes)
    guard let expected = progress.expectedBytes, expected > 0 else {
      return "Downloading the message: \(received)"
    }
    return "Downloading the message: \(received) of \(byteCount(expected))"
  }

  /// A size for people: "512 bytes", "12 KB", "3.4 MB" (decimal units, as Finder counts).
  public nonisolated static func byteCount(_ bytes: Int64) -> String {
    if bytes < 1_000 { return bytes == 1 ? "1 byte" : "\(bytes) bytes" }
    if bytes < 1_000_000 { return "\((bytes + 500) / 1_000) KB" }
    let tenths = (bytes + 50_000) / 100_000
    if tenths < 10_000 { return "\(tenths / 10).\(tenths % 10) MB" }
    let gigaTenths = (bytes + 50_000_000) / 100_000_000
    return "\(gigaTenths / 10).\(gigaTenths % 10) GB"
  }

  /// Starts reading `id` (or shows nothing); `keepShowing` leaves the loaded message shown
  /// until the new read ends.
  private func read(_ id: MessageID?, images: RemoteImageChoice, keepShowing: Bool) {
    task?.cancel()
    task = nil
    generation += 1
    let generation = generation
    settingFailure = nil
    endOpening(.replaced)
    guard let id else {
      current = nil
      state = .empty
      return
    }
    current = (id, images)
    opening = (tracer.begin(.messageOpen), false)
    guard let engine else {
      state = .failed(id, ReadingFailure(.storage, "The mail store is not open."))
      endOpening(.failedOrEmpty)
      return
    }
    if !keepShowing || message?.id != id { state = .loading(id, progress: nil) }
    readsUnderWay += 1
    let progress: @Sendable (BodyProgress) -> Void = { [weak self] progress in
      Task { @MainActor in self?.received(progress, generation: generation) }
    }
    let tracer = tracer
    task = Task { [weak self] in
      let result = await Self.load(
        id, images: images, engine: engine, progress: progress, tracer: tracer)
      self?.finished(result, id: id, generation: generation)
    }
  }

  /// Reads the message and builds what the view shows (headers as text, the document), away
  /// from the main actor: a large message's document takes a while. Marked as `message.read`,
  /// and the document's building as `document.build`, with the document's size in bytes.
  @concurrent private static func load(
    _ id: MessageID, images: RemoteImageChoice, engine: ReadingEngine,
    progress: @escaping @Sendable (BodyProgress) -> Void, tracer: any Tracer
  ) async -> Result<ReadingMessage, ReadingFailure> {
    let reading = tracer.begin(.messageRead)
    defer { tracer.end(reading) }
    let opened: OpenedMessage
    do {
      opened = try await engine.readMessage(id, images, progress)
    } catch {
      return .failure(ReadingFailure(error))
    }
    let building = tracer.begin(.documentBuild)
    let message = ReadingMessage(opened)
    tracer.end(building, value: message.document?.utf8.count ?? 0)
    return .success(message)
  }

  private func received(_ progress: BodyProgress, generation: Int) {
    progressReports += 1
    // Progress of a read that another one replaced is dropped.
    guard generation == self.generation, case .loading(let id, _) = state else { return }
    state = .loading(id, progress: progress)
  }

  private func finished(
    _ result: Result<ReadingMessage, ReadingFailure>, id: MessageID, generation: Int
  ) {
    readsUnderWay -= 1
    // A read that another one replaced: its result is dropped.
    guard generation == self.generation else { return }
    task = nil
    switch result {
    case .success(let message):
      // The document shown while this read ran (a read that keeps showing the message).
      let shown = self.message.flatMap { $0.document == nil ? nil : $0.documentIdentity }
      state = .loaded(message)
      opening?.isLoaded = true
      if message.document == nil {
        // Nothing for the web view to render.
        endOpening(.failedOrEmpty)
      } else if shown == message.documentIdentity {
        // Kept shown while it was read again, and still the same document: the reading view
        // keeps its web view, so no rendering follows.
        endOpening(.alreadyShown)
      }
    case .failure(let failure):
      state = .failed(id, failure)
      endOpening(.failedOrEmpty)
    }
  }
}

/// What makes a message's document another one for the reading view: the message, and whether
/// its remote images are loaded. The reading view makes a new web view, which loads the
/// document, for each identity; a read that gives the identity shown loads nothing.
public struct DocumentIdentity: Hashable, Sendable {
  public var id: MessageID
  public var remoteImages: Bool

  public init(id: MessageID, remoteImages: Bool) {
    self.id = id
    self.remoteImages = remoteImages
  }
}

extension ReadingMessage {
  /// What makes its document another one for the reading view.
  public var documentIdentity: DocumentIdentity {
    DocumentIdentity(id: id, remoteImages: remoteImagesLoaded)
  }
}

/// What the reader needs of the engine. The app's reader uses the engine's methods
/// (``init(_:)``); a test can put its own in between.
struct ReadingEngine: Sendable {
  /// ``MailEngine/MailEngine/readMessage(_:remoteImages:options:progress:)``.
  var readMessage:
    @Sendable (
      MessageID, RemoteImageChoice, @escaping @Sendable (BodyProgress) -> Void
    ) async throws -> OpenedMessage
  /// ``MailEngine/MailEngine/setRemoteImagesAllowed(_:for:)``.
  var setRemoteImagesAllowed: @Sendable (Bool, SenderAddress) async throws -> Void
  /// ``MailEngine/MailEngine/saveAttachment(_:to:)``: blocks its thread while it writes.
  var saveAttachment: @Sendable (MessagePart, URL) async throws -> Void
}

extension ReadingEngine {
  /// The engine's own methods; messages are read with `additionalCharsets` for the charsets
  /// the built-in tables lack.
  init(_ engine: MailEngine, additionalCharsets: (any CharsetDecoder)? = nil) {
    let options = MessageReadingOptions(additionalCharsets: additionalCharsets)
    readMessage = { id, images, progress in
      try await engine.readMessage(
        id, remoteImages: images, options: options, progress: progress)
    }
    setRemoteImagesAllowed = { allowed, sender in
      try await engine.setRemoteImagesAllowed(allowed, for: sender)
    }
    saveAttachment = { part, file in try await engine.saveAttachment(part, to: file) }
  }
}

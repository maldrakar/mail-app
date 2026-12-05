import Foundation
import MailContent
import MailEngine
import MailModel
import MailStore
import MailSync
import Observation

/// The reading view's state: the selected message, read through the engine (0021) with its
/// body fetched on demand when it is not on this Mac, its remote images as the user set for its
/// sender (0009), and its attachments opened or saved.
///
/// Reading changes nothing on the message: no flag, here or on the server.
///
/// Every read runs away from the main actor (the engine parses and sanitises off its actor, on
/// the store's open connection), and only the read of the message shown last may change
/// ``state``: selecting another message while one loads cancels that read, and a result that
/// arrives anyway is dropped. Writing an attachment runs on threads of its own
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
  /// How many reads have not ended yet, stale ones included. For tests.
  private(set) var readsUnderWay = 0

  /// The engine on the open store; set by ``AppModel`` once it is open.
  @ObservationIgnored var engine: MailEngine?
  @ObservationIgnored let copies: AttachmentCopies
  @ObservationIgnored private var task: Task<Void, Never>?
  /// Tells the current read from the ones it replaced.
  @ObservationIgnored private var generation = 0
  /// The message shown, or being read, and how its remote images were chosen.
  @ObservationIgnored private var current: (id: MessageID, images: RemoteImageChoice)?

  init(copies: AttachmentCopies) {
    self.copies = copies
  }

  isolated deinit {
    task?.cancel()
  }

  /// The message shown or being read, if any.
  public var messageID: MessageID? { current?.id }

  /// The loaded message, if one is.
  public var message: ReadingMessage? {
    if case .loaded(let message) = state { message } else { nil }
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
    do {
      try await engine.setRemoteImagesAllowed(allowed, for: sender)
    } catch {
      settingFailure =
        "The setting for \(sender.address) could not be stored. "
        + AddAccountFailure(storing: error).message
      return
    }
    // Read again if the same message is still shown, now as the sender's setting says.
    guard current?.id == message.id else { return }
    read(message.id, images: .senderSetting, keepShowing: true)
  }

  /// Writes a temporary copy of an attachment of the shown message, for opening it in its
  /// default app, and returns its file: owner-only, in a folder of its own in the app's
  /// container, removed when the app quits or starts next. The caller opens it (and refuses
  /// types that run programs, ``AttachmentItem/opensInDefaultApp``).
  public func temporaryCopy(of item: AttachmentItem) async throws(AttachmentFailure) -> URL {
    guard let engine else { throw AttachmentFailure("The mail store is not open.") }
    do {
      return try await copies.copy(item, with: engine)
    } catch let failure as AttachmentFailure {
      throw failure
    } catch {
      throw AttachmentFailure("\(item.name) could not be opened: \(error).")
    }
  }

  /// Saves an attachment of the shown message at `file`, chosen by the user in a save panel.
  /// `replacing` is the identity of the file that was at `file` when the panel returned it
  /// (the panel asked the user whether to replace it): that file, and only that file, is
  /// replaced. Without it, nothing at `file` is ever replaced.
  public func save(_ item: AttachmentItem, to file: URL, replacing: FileIdentity?)
    async throws(AttachmentFailure)
  {
    guard let engine else { throw AttachmentFailure("The mail store is not open.") }
    try await AttachmentSaving.save(item, to: file, replacing: replacing, with: engine)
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
  public static func byteCount(_ bytes: Int64) -> String {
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
    guard let id else {
      current = nil
      state = .empty
      return
    }
    current = (id, images)
    guard let engine else {
      state = .failed(id, ReadingFailure(.storage, "The mail store is not open."))
      return
    }
    if !keepShowing || message?.id != id { state = .loading(id, progress: nil) }
    readsUnderWay += 1
    let progress: @Sendable (BodyProgress) -> Void = { [weak self] progress in
      Task { @MainActor in self?.received(progress, generation: generation) }
    }
    task = Task { [weak self] in
      let result: Result<OpenedMessage, any Error>
      do {
        result = .success(
          try await engine.readMessage(id, remoteImages: images, progress: progress))
      } catch {
        result = .failure(error)
      }
      self?.finished(result, id: id, generation: generation)
    }
  }

  private func received(_ progress: BodyProgress, generation: Int) {
    guard generation == self.generation, case .loading(let id, _) = state else { return }
    state = .loading(id, progress: progress)
  }

  private func finished(_ result: Result<OpenedMessage, any Error>, id: MessageID, generation: Int)
  {
    readsUnderWay -= 1
    // A read that another one replaced: its result is dropped.
    guard generation == self.generation else { return }
    task = nil
    switch result {
    case .success(let opened):
      state = .loaded(ReadingMessage(opened))
    case .failure(let error):
      state = .failed(id, ReadingFailure(error))
    }
  }
}

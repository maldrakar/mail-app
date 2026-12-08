import Foundation
import MailContent
import MailModel
import MailStore
import MailSync
import MailTrace

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Reading a message (0021): its body from the store, fetched on demand when it is not stored,
/// parsed (``MailContent/MessageParser``), its HTML sanitised (``MailContent/HTMLSanitizer``)
/// with the remote images that 0009 allows; its attachments opened or saved; and the per-sender
/// remote-image opt-in.
///
/// Reading changes nothing on the message: no flag, here or on the server (a body is fetched
/// without marking it read). It needs no started engine: an engine that does not sync (another
/// process syncs the store, or nothing does) reads stored messages and fetches the others, as
/// ``body(of:progress:)`` does.
extension MailEngine {
  /// Reads a message for display: its stored body, or the body fetched from the server now
  /// (see ``body(of:progress:)``), parsed, with its HTML sanitised for `remoteImages`.
  ///
  /// The message names its account (0011). Parsing and sanitising run off the engine's actor,
  /// in time linear in the message; malformed or oversized content is still read, as 0021 says
  /// (``MailContent/ReadableMessage/problems``, ``MailContent/SanitizedHTML/problems``).
  ///
  /// - Parameters:
  ///   - message: The message.
  ///   - remoteImages: Whether remote images are kept; by default as the user set for the
  ///     message's sender (``setRemoteImagesAllowed(_:for:)``).
  ///   - options: Limits and additional charsets.
  ///   - progress: Called as the body arrives, when it is fetched.
  /// - Throws: ``MailSync/BodyFetchError`` (``MailSync/BodyFetchError/Kind/messageNotFound``
  ///   for a message that is not stored); ``MailStore/BodyReadError`` when the stored file
  ///   cannot be read; a failure of the store; or `CancellationError`.
  public nonisolated func readMessage(
    _ message: MessageID, remoteImages: RemoteImageChoice = .senderSetting,
    options: MessageReadingOptions = MessageReadingOptions(),
    progress: (@Sendable (BodyProgress) -> Void)? = nil
  ) async throws -> OpenedMessage {
    let (body, data) = try await mappedBody(of: message, progress: progress)
    guard let stored = try await database.message(message) else {
      throw BodyFetchError(.messageNotFound)
    }
    try Task.checkCancellation()
    let parsing = tracer.begin(.messageParse, value: data.count)
    let content = MessageParser(
      limits: options.parserLimits, additionalCharsets: options.additionalCharsets
    ).parse(data)
    tracer.end(parsing, value: data.count)
    let sender = SenderAddress(from: content.from)
    var senderAllows = false
    if let sender { senderAllows = try await database.remoteImagesAllowed(from: sender) }
    let policy: RemoteImagePolicy =
      switch remoteImages {
      case .senderSetting: senderAllows ? .allowed : .blocked
      case .blocked: .blocked
      case .allowed: .allowed
      }
    try Task.checkCancellation()
    let display: MessageDisplay
    if let html = content.html {
      let bytes = html.utf8.count
      let sanitizing = tracer.begin(.htmlSanitize, value: bytes)
      display = .html(
        HTMLSanitizer(limits: options.sanitizerLimits).sanitize(
          html, remoteImages: policy, fallbackText: content.plainText))
      tracer.end(sanitizing, value: bytes)
    } else if let text = content.plainText {
      display = .plain(text)
    } else {
      display = .empty
    }
    var shown: Set<String> = []
    if case .html(let sanitized) = display { shown = sanitized.inlineImages }
    let parts = content.parts(showing: shown)
    return OpenedMessage(
      message: stored, body: body, content: content, display: display, remoteImages: policy,
      sender: sender, senderAllowsRemoteImages: senderAllows, inlineParts: parts.inline,
      attachments: parts.attachments)
  }

  /// The body, mapped. A body the store deleted between returning it and its mapping (the
  /// syncing process evicted it) is asked for once more.
  ///
  /// Marked as `body.fetch`, however it ends; its value is the body's size in bytes, 0 when
  /// it fails.
  private nonisolated func mappedBody(
    of message: MessageID, progress: (@Sendable (BodyProgress) -> Void)?
  ) async throws -> (MessageBody, Data) {
    let fetching = tracer.begin(.bodyFetch)
    var bytes = 0
    defer { tracer.end(fetching, value: bytes) }
    var askedAgain = false
    while true {
      let body = try await body(of: message, progress: progress)
      do {
        let data = try body.mappedData()
        bytes = data.count
        return (body, data)
      } catch let error as BodyReadError where error.kind == .gone && !askedAgain {
        askedAgain = true
      }
    }
  }

  // MARK: Attachments

  /// An attachment's decoded content, read in pieces of at most about `maximumChunkSize` bytes
  /// as they are decoded (see ``MailContent/MessagePart/decodedChunks(maximumChunkSize:)``).
  /// The attachment is one of ``OpenedMessage/attachments`` (or its inline parts); it reads the
  /// message's mapped file, which stays readable however long it is kept, even when the store
  /// deletes the file meanwhile.
  public nonisolated func openAttachment(
    _ attachment: MessagePart, maximumChunkSize: Int = 64 * 1_024
  ) -> MessagePart.DecodedChunks {
    attachment.decodedChunks(maximumChunkSize: maximumChunkSize)
  }

  /// Saves an attachment's decoded content as a new file at `file`, owner-only (mode 0600),
  /// written and flushed to the disk before it returns.
  ///
  /// The file appears at `file` only once it is complete, and never in place of anything: when
  /// anything exists at `file` (a file, a folder, a symbolic link, even one that points
  /// nowhere), or appears there meanwhile, it fails with
  /// ``AttachmentSaveError/Kind/alreadyExists`` and leaves it alone. The content is written
  /// first under a hidden temporary name in the same folder (`.mail-attachment-<UUID>.partial`),
  /// which is removed on any failure or cancellation, but stays behind if the process is killed
  /// meanwhile. On a file system without hard links (some FAT and exFAT volumes), and in a
  /// folder that refuses the temporary name with `EPERM` or `EACCES` (a sandboxed app that a
  /// save panel gave the chosen file only), the file is created exclusively at `file` and
  /// written there instead; a process killed meanwhile then leaves it incomplete under its name.
  ///
  /// The write blocks the thread it runs on until it ends: a caller that must keep the
  /// concurrency pool free runs it on a task executor of its own. It does not check the name: a
  /// caller that takes the name from the sender (``MailContent/MessagePart/fileName``) must
  /// make it safe first.
  ///
  /// - Throws: ``AttachmentSaveError``, or `CancellationError`.
  public nonisolated func saveAttachment(_ attachment: MessagePart, to file: URL) async throws {
    try AttachmentFile.create(at: file, from: { attachment.decodedChunks() })
  }

  /// ``saveAttachment(_:to:)``, calling `preparing` with the descriptor of each file it creates
  /// before anything is written to it and, for the temporary file, before it gets its final
  /// name: a caller that marks the file (an extended attribute such as macOS's quarantine) does
  /// it there, so that the file is never under its name unmarked. An error `preparing` throws
  /// ends the save as any other failure does (nothing is left behind) and is passed on as it is.
  ///
  /// - Throws: ``AttachmentSaveError``, `CancellationError`, or what `preparing` throws.
  public nonisolated func saveAttachment(
    _ attachment: MessagePart, to file: URL, preparing: (Int32) throws -> Void
  ) async throws {
    try AttachmentFile.create(at: file, from: { attachment.decodedChunks() }, preparing: preparing)
  }

  // MARK: Remote images

  /// Allows, or stops allowing, remote images in the messages from `sender`, in every account.
  /// Kept in the store (later synced between the user's devices, 0010); messages read from then
  /// on follow it.
  public nonisolated func setRemoteImagesAllowed(_ allowed: Bool, for sender: SenderAddress)
    async throws
  {
    try await database.setRemoteImagesAllowed(allowed, from: sender)
  }

  /// Whether the user allows remote images from `sender`.
  public nonisolated func remoteImagesAllowed(from sender: SenderAddress) async throws -> Bool {
    try await database.remoteImagesAllowed(from: sender)
  }

  /// The senders whose remote images the user allows, in the order of their addresses.
  public nonisolated func remoteImageSenders() async throws -> [SenderAddress] {
    try await database.remoteImageSenders()
  }
}

/// How a message's remote images are chosen when it is read (0009).
public enum RemoteImageChoice: Sendable, Hashable {
  /// As the user set for the message's sender: allowed only for a sender opted in with
  /// ``MailEngine/setRemoteImagesAllowed(_:for:)``. A message with no From address, or several,
  /// has no sender to opt in, so its images are blocked.
  case senderSetting
  /// Blocked, whatever the sender's setting.
  case blocked
  /// Allowed for this reading only, whatever the sender's setting (which stays as it is).
  case allowed
}

/// Limits and charsets for reading a message.
public struct MessageReadingOptions: Sendable {
  /// The parser's bounds (nesting, parts, header size).
  public var parserLimits: MessageParser.Limits
  /// The sanitiser's bounds (input size, nesting, number of elements).
  public var sanitizerLimits: HTMLSanitizer.Limits
  /// Decodes the charsets that the built-in tables lack; `nil` for the built-in tables only.
  public var additionalCharsets: (any CharsetDecoder)?

  /// Creates options; by default the parser's and the sanitiser's default limits.
  public init(
    parserLimits: MessageParser.Limits = MessageParser.Limits(),
    sanitizerLimits: HTMLSanitizer.Limits = HTMLSanitizer.Limits(),
    additionalCharsets: (any CharsetDecoder)? = nil
  ) {
    self.parserLimits = parserLimits
    self.sanitizerLimits = sanitizerLimits
    self.additionalCharsets = additionalCharsets
  }
}

/// What a message shows as its body.
public enum MessageDisplay: Sendable, Hashable {
  /// Sanitised HTML: a whole document, safe to give the web view of 0009. When the HTML was
  /// over the sanitiser's limits it holds the message's text instead
  /// (``MailContent/SanitizedHTML/problems`` says so).
  case html(SanitizedHTML)
  /// Plain text: the message has no HTML body. It is the sender's text: a terminal needs it
  /// stripped of control characters first.
  case plain(String)
  /// The message has no body to show (only attachments, say).
  case empty
}

/// A message read for display, with everything a reading view needs.
public struct OpenedMessage: Sendable {
  /// The stored message (its account, mailbox, header and flags), as it was when read.
  public let message: Message
  /// The stored body the content was read from.
  public let body: MessageBody
  /// The parsed message: decoded headers, body text, inline parts, attachments, problems.
  public let content: ReadableMessage
  /// The body to show.
  public let display: MessageDisplay
  /// Whether remote images were kept in ``display``.
  public let remoteImages: RemoteImagePolicy
  /// The sender the remote-image opt-in applies to: the message's only From address,
  /// normalised; `nil` when it has none or several, which cannot be opted in.
  public let sender: SenderAddress?
  /// Whether the user allows remote images from ``sender``.
  public let senderAllowsRemoteImages: Bool
  /// The images ``display`` shows in place (``MailContent/ReadableMessage/parts(showing:)``).
  public let inlineParts: [MessagePart]
  /// Every other part of the message, in its order: attachments, attached messages, and the
  /// images ``display`` does not show in place. A part is never in neither list.
  public let attachments: [MessagePart]

  /// The message's identifier.
  public var id: MessageID { message.id }
  /// The account the message belongs to.
  public var accountID: AccountID { message.accountID }
}

/// An attachment could not be saved.
public struct AttachmentSaveError: Error, Hashable, Sendable, CustomStringConvertible {
  /// What kind of failure it is.
  public enum Kind: String, Hashable, Sendable {
    /// Something exists at the path already; it was left as it is.
    case alreadyExists
    /// Creating, writing or flushing the file failed (see ``code``); nothing is left behind.
    case failed
  }

  /// What kind of failure it is.
  public var kind: Kind
  /// The system's error number.
  public var code: Int32

  /// Creates an error.
  public init(_ kind: Kind, code: Int32) {
    self.kind = kind
    self.code = code
  }

  public var description: String {
    switch kind {
    case .alreadyExists: "the file already exists"
    case .failed: "the file could not be written: \(String(cString: strerror(code)))"
    }
  }
}

/// Writes a new file, owner-only, that appears under its name only once it is complete, and never
/// in place of anything.
///
/// The content goes to a new file with a random hidden name in the same folder
/// (`.mail-attachment-<UUID>.partial`), created exclusively, flushed, then hard-linked to the
/// final name: `link` creates the name in one step and fails when anything exists there, even
/// a symbolic link that points nowhere, without following it. The temporary name is then
/// removed. A file system without hard links (some FAT and exFAT volumes) gets the file created
/// exclusively under its final name and written there, as complete only when this returns. So
/// does a folder that refuses the temporary name with `EPERM` or `EACCES` while the final name
/// may still be allowed: a sandboxed app that a save panel gave the chosen file only.
enum AttachmentFile {
  /// Gives the file at the first path the second as a new name: 0, or the error number.
  typealias Linker = @Sendable (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
  /// Opens the path with the flags and mode given: a descriptor, or -1 and the error number.
  typealias Opener = @Sendable (UnsafePointer<CChar>, Int32, mode_t) -> (Int32, Int32)

  static let systemLink: Linker = { link($0, $1) == 0 ? 0 : errno }
  static let systemOpen: Opener = { path, flags, mode in
    let descriptor = open(path, flags, mode)
    return (descriptor, descriptor < 0 ? errno : 0)
  }

  /// The error numbers with which creating the temporary name says that the folder refuses it,
  /// while the final name may be allowed (a sandbox that grants one file).
  static let temporaryRefused: [Int32] = [EPERM, EACCES]

  /// The error numbers with which `link` says the file system has no hard links.
  static let linkUnsupported: [Int32] = [EPERM, ENOTSUP, EOPNOTSUPP, ENOSYS]

  /// The prefix and suffix of the temporary names.
  static let temporaryPrefix = ".mail-attachment-"
  static let temporarySuffix = ".partial"

  /// Writes the content `chunks` makes (once, or twice on a file system without hard links)
  /// as a new file at `url`, calling `preparing` with each file's descriptor before writing to
  /// it (``MailEngine/saveAttachment(_:to:preparing:)``).
  static func create<Chunks: Sequence<Data>>(
    at url: URL, from chunks: () -> Chunks, link: Linker = systemLink, open: Opener = systemOpen,
    preparing: (Int32) throws -> Void = { _ in }
  ) throws {
    // Fails early without writing anything; `link` decides, should something appear meanwhile.
    if try exists(url) { throw AttachmentSaveError(.alreadyExists, code: EEXIST) }
    let temporary = url.deletingLastPathComponent().appendingPathComponent(
      temporaryPrefix + UUID().uuidString + temporarySuffix)
    let descriptor: Int32
    do {
      descriptor = try writeNew(temporary, chunks(), open: open, preparing: preparing)
    } catch let error as AttachmentSaveError
      where error.kind == .failed && temporaryRefused.contains(error.code)
    {
      // The exclusive create decides, should something appear at `url` meanwhile.
      try finish(writeNew(url, chunks(), open: open, preparing: preparing), of: url)
      return
    }
    let code: Int32
    do {
      code = try path(of: temporary) { from in try path(of: url) { to in link(from, to) } }
    } catch {
      removeIfOpen(temporary, descriptor)
      _ = close(descriptor)
      throw error
    }
    // The temporary name goes while the file is still open: its inode number cannot pass to
    // another file before that.
    removeIfOpen(temporary, descriptor)
    switch code {
    case 0:
      try finish(descriptor, of: url)
      syncFolder(of: url)
    case EEXIST:
      _ = close(descriptor)
      throw AttachmentSaveError(.alreadyExists, code: EEXIST)
    case _ where linkUnsupported.contains(code):
      _ = close(descriptor)
      try finish(writeNew(url, chunks(), open: open, preparing: preparing), of: url)
    default:
      _ = close(descriptor)
      throw AttachmentSaveError(.failed, code: code)
    }
  }

  /// Creates `url` exclusively, calls `preparing` with its descriptor, writes `chunks` to it
  /// and flushes it; deletes it again on any failure or cancellation. Returns its descriptor,
  /// still open, for the caller to close (``finish(_:of:)``).
  private static func writeNew(
    _ url: URL, _ chunks: some Sequence<Data>, open: Opener, preparing: (Int32) throws -> Void
  ) throws -> Int32 {
    // errno is read before the path's buffer is released, which may change it.
    let (descriptor, openError) = try path(of: url) { path in
      open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    }
    guard descriptor >= 0 else {
      throw AttachmentSaveError(openError == EEXIST ? .alreadyExists : .failed, code: openError)
    }
    do {
      // The mode asked for is reduced by the umask; make it exact.
      guard fchmod(descriptor, 0o600) == 0 else { throw AttachmentSaveError(.failed, code: errno) }
      try preparing(descriptor)
      for chunk in chunks {
        try Task.checkCancellation()
        try chunk.withUnsafeBytes { try writeAll(descriptor, $0) }
      }
      guard fsync(descriptor) == 0 else { throw AttachmentSaveError(.failed, code: errno) }
    } catch {
      removeIfOpen(url, descriptor)
      _ = close(descriptor)
      throw error
    }
    return descriptor
  }

  /// Closes `descriptor`, of the new file at `url`. When closing fails (a write the file system
  /// reports only then), the file is deleted, compared through a duplicate descriptor that
  /// keeps it open meanwhile, and the failure thrown.
  private static func finish(_ descriptor: Int32, of url: URL) throws {
    let keeper = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    guard keeper >= 0 else {
      let code = errno
      removeIfOpen(url, descriptor)
      _ = close(descriptor)
      throw AttachmentSaveError(.failed, code: code)
    }
    if close(descriptor) == 0 {
      _ = close(keeper)
      return
    }
    let code = errno
    removeIfOpen(url, keeper)
    _ = close(keeper)
    throw AttachmentSaveError(.failed, code: code)
  }

  private static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) throws {
    guard let base = bytes.baseAddress else { return }
    var offset = 0
    while offset < bytes.count {
      let count = write(descriptor, base + offset, bytes.count - offset)
      if count < 0 {
        let code = errno
        if code == EINTR { continue }
        throw AttachmentSaveError(.failed, code: code)
      }
      offset += count
    }
  }

  /// Calls `body` with the file system path of `url`; errno is the caller's to read.
  private static func path<T>(of url: URL, _ body: (UnsafePointer<CChar>) throws -> T) throws
    -> T
  {
    try url.withUnsafeFileSystemRepresentation { path in
      guard let path else { throw AttachmentSaveError(.failed, code: EINVAL) }
      return try body(path)
    }
  }

  /// Whether anything, even a symbolic link that points nowhere, is at `url`.
  private static func exists(_ url: URL) throws -> Bool {
    try path(of: url) { path in
      var status = stat()
      return lstat(path, &status) == 0
    }
  }

  /// Flushes the folder holding `url`, so that its new name is on the disk too; best effort.
  private static func syncFolder(of url: URL) {
    try? path(of: url.deletingLastPathComponent()) { path in
      let descriptor = open(path, O_RDONLY | O_CLOEXEC)
      guard descriptor >= 0 else { return }
      _ = fsync(descriptor)
      _ = close(descriptor)
    }
  }

  /// Deletes the file at `url` if it is still the one open as `descriptor`: never a file that
  /// replaced it meanwhile. The caller keeps the descriptor open until this returns, so that
  /// the file's device and inode numbers cannot pass to another file before they are compared.
  static func removeIfOpen(_ url: URL, _ descriptor: Int32) {
    var created = stat()
    guard fstat(descriptor, &created) == 0 else { return }
    try? path(of: url) { path in
      var current = stat()
      guard lstat(path, &current) == 0, current.st_dev == created.st_dev,
        current.st_ino == created.st_ino
      else { return }
      _ = unlink(path)
    }
  }
}

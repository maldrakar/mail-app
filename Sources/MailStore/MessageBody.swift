import Foundation
import MailModel

/// A message's complete raw content (RFC 5322), exactly as the server sent it, stored as a file
/// on the device.
///
/// The body is never held in memory by the engine: read it from the file, mapped
/// (``mappedData()``) or streamed (``openForReading()``), so that a message with a 50 MB
/// attachment does not cost 50 MB of memory.
///
/// The file belongs to the store: read it, never change or move it. It stays while its message
/// is stored and inside the account's retention period, or was opened recently (see the sync
/// engine's policy); an open file handle or mapping stays readable even if the store deletes
/// the file meanwhile.
public struct MessageBody: Hashable, Sendable {
  /// The message the body belongs to.
  public var messageID: MessageID
  /// Where the body is stored.
  public var fileURL: URL
  /// The size of the body in bytes.
  public var size: Int64

  /// Creates a value.
  public init(messageID: MessageID, fileURL: URL, size: Int64) {
    self.messageID = messageID
    self.fileURL = fileURL
    self.size = size
  }

  /// The body's bytes, mapped from the file rather than read into memory: pages are loaded when
  /// they are read, and the system can drop them again.
  public func mappedData() throws -> Data {
    try Data(contentsOf: fileURL, options: .alwaysMapped)
  }

  /// Opens the body's file for reading, for reading it in chunks.
  public func openForReading() throws -> FileHandle {
    try FileHandle(forReadingFrom: fileURL)
  }
}

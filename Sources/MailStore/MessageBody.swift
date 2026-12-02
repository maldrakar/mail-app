import Foundation
import GRDB
import MailModel

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// A message's complete raw content (RFC 5322), exactly as the server sent it, stored as a file
/// on the device.
///
/// The body is never held in memory by the engine: read it from the file, mapped
/// (``mappedData()``) or streamed (``openForReading()``), so that a message with a 50 MB
/// attachment does not cost 50 MB of memory.
///
/// Map or open it once, right after getting the value, and keep the mapping or the handle while
/// reading: they stay readable even if the store deletes the file meanwhile (its message was
/// deleted, or its body evicted), whereas a later call opens the file by its name again and then
/// fails with ``BodyReadError/Kind/gone``. Get a new value from the engine then.
///
/// The file belongs to the store: read it, never change or move it.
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
  ///
  /// - Throws: ``BodyReadError``.
  public func mappedData() throws -> Data {
    let descriptor = try openChecked()
    defer { _ = close(descriptor) }
    guard size > 0 else { return Data() }
    let length = Int(size)
    guard let address = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, 0),
      address != UnsafeMutableRawPointer(bitPattern: -1)
    else { throw BodyReadError(.failed, code: errno) }
    return Data(
      bytesNoCopy: address, count: length,
      deallocator: .custom { pointer, count in _ = munmap(pointer, count) })
  }

  /// Opens the body's file for reading, for reading it in chunks.
  ///
  /// - Throws: ``BodyReadError``.
  public func openForReading() throws -> FileHandle {
    FileHandle(fileDescriptor: try openChecked(), closeOnDealloc: true)
  }

  /// Opens the file without following a symbolic link, and checks that it is the body: a
  /// regular file of ``size`` bytes.
  private func openChecked() throws -> Int32 {
    let descriptor = fileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    }
    guard descriptor >= 0 else {
      let code = errno
      throw BodyReadError(code == ENOENT || code == ELOOP ? .gone : .failed, code: code)
    }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      let code = errno
      _ = close(descriptor)
      throw BodyReadError(.failed, code: code)
    }
    guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), Int64(info.st_size) == size else {
      // Replaced or damaged since the value was made.
      _ = close(descriptor)
      throw BodyReadError(.gone, code: ENOENT)
    }
    return descriptor
  }
}

/// A stored body could not be read.
public struct BodyReadError: Error, Hashable, Sendable, CustomStringConvertible {
  /// What kind of failure it is.
  public enum Kind: String, Hashable, Sendable {
    /// The file is no longer the body: the store deleted it (its message was deleted, or its
    /// body evicted) or replaced it. Ask the engine for the body again.
    case gone
    /// Reading failed (see ``code``).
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

  public var description: String { "\(kind.rawValue) (error \(code))" }
}

/// Tells local storage failures apart, for errors that callers can act on.
package enum StorageFailure {
  /// Whether `error` is a failure of local storage (a body file or the database).
  package static func isStorage(_ error: any Error) -> Bool {
    error is BodyFileError || error is DatabaseError || error is MailStoreError
  }

  /// Whether `error` means the device (or the user's quota) is full.
  package static func isOutOfSpace(_ error: any Error) -> Bool {
    if let error = error as? BodyFileError { return error.isOutOfSpace }
    if let error = error as? DatabaseError { return error.resultCode == .SQLITE_FULL }
    return false
  }

  /// Whether `error` means that another process kept the database locked for longer than
  /// ``MailDatabase/busyTimeout``.
  package static func isBusy(_ error: any Error) -> Bool {
    guard let error = error as? DatabaseError else { return false }
    return error.resultCode == .SQLITE_BUSY || error.resultCode == .SQLITE_LOCKED
  }

  /// What failed, for a user or a log: no mail content, no path, no SQL.
  package static func detail(_ error: any Error) -> String {
    if let error = error as? BodyFileError { return error.description }
    if let error = error as? DatabaseError {
      return "the database failed (SQLite error \(error.resultCode.rawValue))"
    }
    if let error = error as? MailStoreError { return "the store failed: \(error)" }
    return "a local operation failed"
  }
}

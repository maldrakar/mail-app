import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// macOS's quarantine mark on the files the client writes from a message (`attachment save`,
/// `show --output`): the `com.apple.quarantine` extended attribute, which makes Gatekeeper
/// check an app, script or installer and ask before it first runs, as for a file a mail app or
/// a browser downloaded. Elsewhere there is no such mark, and nothing is done.
///
/// The file is marked through its descriptor right after it is created, before anything is
/// written to it and before it has its final name. A file that cannot be marked is not saved:
/// the save fails, with nothing left behind.
enum Quarantine {
  /// The extended attribute's name.
  static let attribute = "com.apple.quarantine"

  /// The flags macOS's Launch Services writes for a file it marks as an email attachment.
  static let flags = "0081"

  /// The attribute's value, in the system's format: `flags;time;agent;id`, the time in
  /// seconds since 1970 in hexadecimal, the agent the program that wrote the file, the id a
  /// new UUID.
  static func value(at date: Date = Date(), id: UUID = UUID()) -> String {
    let seconds = UInt64(max(0, date.timeIntervalSince1970.rounded(.down)))
    let time = String(seconds, radix: 16)
    let padded = String(repeating: "0", count: max(0, 8 - time.count)) + time
    return "\(flags);\(padded);\(AppIdentity.name);\(id.uuidString)"
  }

  /// Marking a file failed.
  struct Failure: Error, CustomStringConvertible {
    /// The system's error number.
    var code: Int32
    var description: String { String(cString: strerror(code)) }
  }

  /// Marks the file open as `descriptor` (on macOS; elsewhere does nothing).
  ///
  /// - Throws: ``Failure``.
  static func mark(_ descriptor: Int32) throws {
    #if canImport(Darwin)
      let bytes = Array(value().utf8)
      let result = bytes.withUnsafeBytes { buffer in
        fsetxattr(descriptor, attribute, buffer.baseAddress, buffer.count, 0, 0)
      }
      guard result == 0 else { throw Failure(code: errno) }
    #endif
  }

  /// The error a command reports when it could not mark `path`.
  static func error(_ failure: Failure, saving path: String) -> CLIError {
    CLIError(
      .failed,
      "Cannot save \(path): it could not be marked as downloaded (quarantined): \(failure).")
  }
}

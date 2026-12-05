import Foundation
import Testing

@testable import MailAppModel

/// A file's identity, which decides whether a save may replace the file the user confirmed:
/// device and inode alone do not tell a file from another that got the freed inode number.
@Suite struct FileIdentityTests {
  private typealias Time = FileIdentity.Time

  private static func identity(
    device: UInt64 = 1, inode: UInt64 = 42, size: Int64 = 3_000,
    changed: Time = Time(seconds: 1_700_000_000, nanoseconds: 123_456_789),
    born: Time? = Time(seconds: 1_600_000_000, nanoseconds: 5)
  ) -> FileIdentity {
    FileIdentity(device: device, inode: inode, size: size, changed: changed, born: born)
  }

  @Test func theSameNoteIsTheSameFile() {
    #expect(Self.identity() == Self.identity())
    #expect(Self.identity(born: nil) == Self.identity(born: nil))
  }

  @Test func aReusedInodeIsAnotherFile() {
    // Same device and inode, as when a file system reuses a freed inode number at once.
    let noted = Self.identity()
    #expect(
      Self.identity(changed: Time(seconds: 1_700_000_000, nanoseconds: 123_456_790)) != noted,
      "a nanosecond later")
    #expect(Self.identity(changed: Time(seconds: 1_700_000_001, nanoseconds: 123_456_789)) != noted)
    #expect(Self.identity(size: 5) != noted, "same change time, another size")
    #expect(
      Self.identity(born: Time(seconds: 1_600_000_000, nanoseconds: 6)) != noted,
      "same change time and size, created later")
    #expect(Self.identity(device: 2) != noted)
    #expect(Self.identity(inode: 43) != noted)
  }

  @Test func aFileWrittenInPlaceIsChanged() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "FileIdentityTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("a.bin")
    try Data("first".utf8).write(to: file)
    let noted = try #require(FileIdentity(of: file))
    #expect(FileIdentity(of: file) == noted, "untouched")

    // Appended to, keeping its inode: another size by construction.
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(" and more".utf8))
    try handle.close()
    #expect(FileIdentity(of: file) != noted)
  }
}

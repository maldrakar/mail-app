import Foundation
import Testing

@testable import MailEngine

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// How an attachment is saved: complete before it has its name, never in place of anything,
/// nothing left behind on failure.
@Suite struct AttachmentFileTests {
  /// Pieces of content that call `watch` before handing out each one.
  struct Watched: Sequence {
    let pieces: [Data]
    let watch: @Sendable () -> Void

    func makeIterator() -> AnyIterator<Data> {
      var iterator = pieces.makeIterator()
      return AnyIterator {
        watch()
        return iterator.next()
      }
    }
  }

  /// The names opened, in order, from any thread.
  final class OpenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [String] = []

    func append(_ name: String) { lock.withLock { opened.append(name) } }
    var names: [String] { lock.withLock { opened } }
  }

  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
    "AttachmentFile-\(UUID().uuidString)", isDirectory: true)
  let pieces = [Data("first,".utf8), Data("second,".utf8), Data("third".utf8)]
  var content: Data { pieces.reduce(Data(), +) }

  init() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }

  func names() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
  }

  func isTemporary(_ name: String) -> Bool {
    name.hasPrefix(AttachmentFile.temporaryPrefix) && name.hasSuffix(AttachmentFile.temporarySuffix)
  }

  static func mode(_ url: URL) -> mode_t? {
    var status = stat()
    guard stat(url.path, &status) == 0 else { return nil }
    return status.st_mode & 0o777
  }

  @Test func theFileHasItsNameOnlyOnceComplete() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    let folder = folder
    let watched = Watched(pieces: pieces) {
      // While it is written: a temporary file, nothing under the final name.
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      #expect(!names.contains("notes.txt"))
      #expect(names.count == 1)
    }
    try AttachmentFile.create(at: file, from: { watched })
    #expect(try Data(contentsOf: file) == content)
    #expect(Self.mode(file) == 0o600)
    #expect(names() == ["notes.txt"])
  }

  /// Another file that appears under the name while the content is written wins; the temporary
  /// file goes.
  @Test func aFileThatAppearsMeanwhileIsLeftAlone() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    let watched = Watched(pieces: pieces) {
      if !FileManager.default.fileExists(atPath: file.path) {
        #expect(FileManager.default.createFile(atPath: file.path, contents: Data("theirs".utf8)))
      }
    }
    #expect(throws: AttachmentSaveError(.alreadyExists, code: EEXIST)) {
      try AttachmentFile.create(at: file, from: { watched })
    }
    #expect(try Data(contentsOf: file) == Data("theirs".utf8))
    #expect(names() == ["notes.txt"])
  }

  /// Without hard links, the file is created exclusively under its name and written there.
  @Test func aFileSystemWithoutHardLinksGetsTheFileDirectly() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    for (index, code) in [EPERM, ENOTSUP, EOPNOTSUPP].enumerated() {
      let file = folder.appendingPathComponent("notes-\(index).txt")
      try AttachmentFile.create(at: file, from: { pieces }, link: { _, _ in code })
      #expect(try Data(contentsOf: file) == content)
      #expect(Self.mode(file) == 0o600)
    }
    #expect(!names().contains(where: isTemporary))
  }

  /// A folder that refuses the temporary name (a sandboxed app given only the chosen file, by a
  /// save panel) gets the file created exclusively under its name, and never in place of
  /// anything.
  @Test func aFolderThatRefusesTheTemporaryNameGetsTheFileDirectly() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    for code in [EPERM, EACCES] {
      let opens = OpenLog()
      let refusing: AttachmentFile.Opener = { path, flags, mode in
        let name = URL(fileURLWithPath: String(cString: path)).lastPathComponent
        opens.append(name)
        if name.hasPrefix(AttachmentFile.temporaryPrefix) { return (-1, code) }
        return AttachmentFile.systemOpen(path, flags, mode)
      }
      let file = folder.appendingPathComponent("notes-\(code).txt")
      try AttachmentFile.create(at: file, from: { pieces }, open: refusing)
      #expect(try Data(contentsOf: file) == content)
      #expect(Self.mode(file) == 0o600)
      #expect(opens.names.count == 2)
      #expect(opens.names.last == file.lastPathComponent)

      // Something at the name meanwhile (a save panel's placeholder, another program's file)
      // is never replaced.
      let theirs = folder.appendingPathComponent("theirs-\(code).txt")
      let appearing: AttachmentFile.Opener = { path, flags, mode in
        let name = URL(fileURLWithPath: String(cString: path)).lastPathComponent
        if name.hasPrefix(AttachmentFile.temporaryPrefix) {
          _ = FileManager.default.createFile(atPath: theirs.path, contents: Data("theirs".utf8))
          return (-1, code)
        }
        return AttachmentFile.systemOpen(path, flags, mode)
      }
      #expect(throws: AttachmentSaveError(.alreadyExists, code: EEXIST)) {
        try AttachmentFile.create(at: theirs, from: { pieces }, open: appearing)
      }
      #expect(try Data(contentsOf: theirs) == Data("theirs".utf8))
    }
    #expect(!names().contains(where: isTemporary))
  }

  /// Another failure to create the temporary name fails the save, with nothing left behind.
  @Test func anotherFailureOfTheTemporaryNameLeavesNothing() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    let failing: AttachmentFile.Opener = { _, _, _ in (-1, ENOSPC) }
    #expect(throws: AttachmentSaveError(.failed, code: ENOSPC)) {
      try AttachmentFile.create(at: file, from: { pieces }, open: failing)
    }
    #expect(names().isEmpty)
  }

  @Test func aFailedLinkLeavesNothing() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    #expect(throws: AttachmentSaveError(.failed, code: EIO)) {
      try AttachmentFile.create(at: file, from: { pieces }, link: { _, _ in EIO })
    }
    #expect(names().isEmpty)
  }

  /// The file is prepared (marked) once it exists, before anything is written to it and before
  /// it has its final name; a failure to prepare it fails the save, with nothing left behind.
  @Test func theFileIsPreparedBeforeItHasItsName() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    let folder = folder
    var prepared = 0
    try AttachmentFile.create(
      at: file, from: { pieces },
      preparing: { descriptor in
        prepared += 1
        var status = stat()
        #expect(fstat(descriptor, &status) == 0)
        #expect(status.st_size == 0)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        #expect(names.count == 1)
        #expect(!names.contains("notes.txt"))
      })
    #expect(prepared == 1)
    #expect(try Data(contentsOf: file) == content)

    struct Refused: Error, Equatable {}
    let other = folder.appendingPathComponent("other.txt")
    #expect(throws: Refused()) {
      try AttachmentFile.create(at: other, from: { pieces }, preparing: { _ in throw Refused() })
    }
    // Directly under the final name too (no hard links).
    #expect(throws: Refused()) {
      try AttachmentFile.create(
        at: other, from: { pieces }, link: { _, _ in ENOTSUP },
        preparing: { _ in
          if !FileManager.default.fileExists(atPath: other.path) { return }
          throw Refused()
        })
    }
    #expect(names() == ["notes.txt"])
  }

  /// A file that took the name of the one created is never deleted in its place: the one
  /// created is compared while it is still open.
  @Test func aFileThatReplacedTheCreatedOneIsNotRemoved() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    let theirs = folder.appendingPathComponent("theirs.txt")
    #expect(FileManager.default.createFile(atPath: file.path, contents: Data("ours".utf8)))
    #expect(FileManager.default.createFile(atPath: theirs.path, contents: Data("theirs".utf8)))
    let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
    try #require(descriptor >= 0)
    defer { _ = close(descriptor) }
    #expect(rename(theirs.path, file.path) == 0)
    AttachmentFile.removeIfOpen(file, descriptor)
    #expect(try Data(contentsOf: file) == Data("theirs".utf8))

    let ours = open(file.path, O_RDONLY | O_CLOEXEC)
    try #require(ours >= 0)
    defer { _ = close(ours) }
    AttachmentFile.removeIfOpen(file, ours)
    #expect(names().isEmpty)
  }

  /// A save cancelled while it writes deletes what it wrote.
  @Test func aCancelledSaveLeavesNothing() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    let pieces = pieces
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try AttachmentFile.create(at: file, from: { pieces })
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(names().isEmpty)
  }
}

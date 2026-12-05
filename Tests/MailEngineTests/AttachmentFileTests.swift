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

  @Test func aFailedLinkLeavesNothing() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("notes.txt")
    #expect(throws: AttachmentSaveError(.failed, code: EIO)) {
      try AttachmentFile.create(at: file, from: { pieces }, link: { _, _ in EIO })
    }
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

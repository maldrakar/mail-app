import Foundation
import MailModel
import Testing

@testable import MailContent

/// A 50 MB attachment is written a piece at a time: the sink never sees more than the writer's
/// buffer, and the message read back gives the attachment's bytes.
@Suite struct MessageWriterLargeAttachmentTests {
  static let size = 50 * 1_024 * 1_024

  /// The attachment's byte at `offset`: not periodic within a Base64 line or a piece.
  static func byte(at offset: Int) -> UInt8 {
    UInt8(truncatingIfNeeded: (UInt64(offset) &* 0x9E37_79B9_7F4A_7C15) >> 56)
  }

  /// Records the size of every piece it is given and appends it to a file.
  struct RecordingFileSink: MessageSink {
    let handle: FileHandle
    var largest = 0
    var pieces = 0
    var total = 0

    mutating func write(_ bytes: UnsafeRawBufferPointer) throws {
      largest = max(largest, bytes.count)
      pieces += 1
      total += bytes.count
      try handle.write(contentsOf: Data(bytes))
    }
  }

  @Test func fiftyMegabytesWithBoundedMemory() throws {
    let directory = try WriterTest.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let attachmentURL = directory.appendingPathComponent("large.bin")
    let messageURL = directory.appendingPathComponent("message.eml")

    // The attachment, written a megabyte at a time.
    #expect(FileManager.default.createFile(atPath: attachmentURL.path, contents: nil))
    let attachmentHandle = try FileHandle(forWritingTo: attachmentURL)
    var chunk = [UInt8](repeating: 0, count: 1 << 20)
    for start in stride(from: 0, to: Self.size, by: chunk.count) {
      for index in chunk.indices { chunk[index] = Self.byte(at: start + index) }
      try attachmentHandle.write(contentsOf: Data(chunk))
    }
    try attachmentHandle.close()

    #expect(FileManager.default.createFile(atPath: messageURL.path, contents: nil))
    let handle = try FileHandle(forWritingTo: messageURL)
    var sink = RecordingFileSink(handle: handle)
    var random = SeededGenerator(seed: 50)
    let message = WriterTest.message(
      text: "A large file.\n",
      attachments: [OutgoingAttachment(file: attachmentURL, mediaType: "application/octet-stream")])
    let result = try MessageWriter().write(message, to: &sink, random: &random)
    try handle.close()

    // Bounded: no piece over the writer's buffer, and the message came in many pieces.
    #expect(sink.largest <= MessageWriter.chunkSize)
    #expect(sink.pieces >= sink.total / MessageWriter.chunkSize)
    #expect(sink.total == Int(result.byteCount))
    // Base64 in lines of 76 characters and CRLF: 4/3 of the size, plus the header and text.
    let encoded = (Self.size + 2) / 3 * 4
    let lines = (Self.size + 56) / 57
    #expect(sink.total > encoded + 2 * (lines - 1))
    #expect(sink.total < encoded + 2 * lines + 2_000)

    // Read back from the mapped file: the same bytes, piece by piece.
    let data = try Data(contentsOf: messageURL, options: .alwaysMapped)
    #expect(data.count == sink.total)
    let parsed = MessageParser().parse(data)
    #expect(parsed.plainText == "A large file.\n")
    let part = try #require(parsed.attachments.first)
    #expect(part.fileName == "large.bin")
    var offset = 0
    var mismatch: Int?
    for piece in part.decodedChunks(maximumChunkSize: 1 << 20) {
      piece.withUnsafeBytes { bytes in
        for index in 0..<bytes.count where mismatch == nil {
          if bytes[index] != Self.byte(at: offset + index) { mismatch = offset + index }
        }
      }
      offset += piece.count
    }
    #expect(mismatch == nil)
    #expect(offset == Self.size)
  }
}

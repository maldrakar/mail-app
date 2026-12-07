import Foundation
import MailModel
import Testing

@testable import MailContent

/// A large attachment is read and encoded a piece at a time: no read from its file, no piece
/// encoded and no buffer goes over the writer's fixed sizes, the file is read through the
/// writer's own reads (not loaded whole some other way), the sink never sees more than the
/// writer's output buffer, and the message read back gives the attachment's bytes.
///
/// By default a few megabytes (many Base64 pieces and output chunks); 50 MB on request:
///
///     MAIL_WRITER_LARGE=1 swift test --filter MessageWriterLargeAttachmentTests
@Suite struct MessageWriterLargeAttachmentTests {
  /// The attachment's content repeats this block, whose length (a prime) lines up with neither
  /// a Base64 line, a piece nor a chunk.
  static let block: Data = {
    var generator = SeededGenerator(seed: 0x5EED)
    var bytes = [UInt8]()
    bytes.reserveCapacity(65_528)
    while bytes.count < 65_521 {
      withUnsafeBytes(of: generator.next()) { bytes.append(contentsOf: $0) }
    }
    return Data(bytes.prefix(65_521))
  }()

  /// `count` bytes of the attachment from `offset`.
  static func content(at offset: Int, count: Int) -> Data {
    var result = Data(capacity: count)
    var position = offset
    while result.count < count {
      let start = position % block.count
      let end = min(block.count, start + count - result.count)
      result.append(block[start..<end])
      position += end - start
    }
    return result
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

  @Test func severalMegabytesWithBoundedMemory() throws {
    try Self.writeAndReadBack(size: 4 * 1_024 * 1_024 + 1_001)
  }

  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["MAIL_WRITER_LARGE"] == "1"),
    .timeLimit(.minutes(2)))
  func fiftyMegabytesWithBoundedMemory() throws {
    try Self.writeAndReadBack(size: 50 * 1_024 * 1_024)
  }

  static func writeAndReadBack(size: Int) throws {
    let directory = try WriterTest.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let attachmentURL = directory.appendingPathComponent("large.bin")
    let messageURL = directory.appendingPathComponent("message.eml")

    // The attachment, written a megabyte at a time.
    #expect(FileManager.default.createFile(atPath: attachmentURL.path, contents: nil))
    let attachmentHandle = try FileHandle(forWritingTo: attachmentURL)
    for start in stride(from: 0, to: size, by: 1 << 20) {
      try attachmentHandle.write(contentsOf: content(at: start, count: min(1 << 20, size - start)))
    }
    try attachmentHandle.close()

    #expect(FileManager.default.createFile(atPath: messageURL.path, contents: nil))
    let handle = try FileHandle(forWritingTo: messageURL)
    var sink = RecordingFileSink(handle: handle)
    var random = SeededGenerator(seed: 50)
    let message = WriterTest.message(
      text: "A large file.\n",
      attachments: [OutgoingAttachment(file: attachmentURL, mediaType: "application/octet-stream")])
    let prepared = try PreparedMessage(message, options: .init(), random: &random)
    var measure = WriteMeasure()
    let result = try prepared.write(to: &sink, measure: &measure)
    try handle.close()

    // Bounded: the whole file came through the writer's reads, none over a piece; no piece
    // encoded and no encoding buffer over their fixed sizes; no chunk over the output buffer.
    #expect(measure.fileBytesRead == Int64(size))
    #expect(measure.largestFileRead == Base64Writer.bytesPerPiece)
    // What was read and not written out yet never passes a piece: the file is never read ahead
    // of the output.
    #expect(measure.largestReadAhead > 0)
    #expect(measure.largestReadAhead <= Base64Writer.bytesPerPiece)
    #expect(measure.largestPiece <= Base64Writer.bytesPerPiece)
    #expect(measure.largestEncodeBuffer <= Base64Writer.encodedPieceLength)
    #expect(sink.largest <= MessageWriter.chunkSize)
    #expect(sink.pieces >= sink.total / MessageWriter.chunkSize)
    #expect(sink.total == Int(result.byteCount))
    // Base64 in lines of 76 characters and CRLF: 4/3 of the size, plus the header and text.
    let encoded = (size + 2) / 3 * 4
    let lines = (size + 56) / 57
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
    for piece in part.decodedChunks(maximumChunkSize: 1 << 20) where mismatch == nil {
      if piece != content(at: offset, count: piece.count) { mismatch = offset }
      offset += piece.count
    }
    #expect(mismatch == nil)
    #expect(offset == size)
  }
}

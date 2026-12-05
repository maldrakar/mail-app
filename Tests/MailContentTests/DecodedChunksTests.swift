import Foundation
import Testing

@testable import MailContent

/// An attachment read in pieces (``MessagePart/decodedChunks(maximumChunkSize:)``) gives exactly
/// what decoding it at once gives, whatever the piece size and the encoding.
@Suite struct DecodedChunksTests {
  static let chunkSizes = [1, 2, 3, 4, 5, 7, 16, 63, 64, 1_000, 1 << 20]

  /// A message with one attachment of `encoding` holding `encoded` as its content.
  static func part(_ encoded: String, encoding: String) throws -> MessagePart {
    let raw = Data(
      """
      From: a@example.com\r
      Content-Type: multipart/mixed; boundary=b\r
      \r
      --b\r
      Content-Type: text/plain\r
      \r
      Text.\r
      --b\r
      Content-Type: application/octet-stream; name=file.bin\r
      Content-Transfer-Encoding: \(encoding)\r
      Content-Disposition: attachment; filename=file.bin\r
      \r
      \(encoded)\r
      --b--\r

      """.utf8)
    return try #require(MessageParser().parse(raw).attachments.first)
  }

  static func check(_ part: MessagePart, _ label: String) {
    let whole = part.decodedData()
    for size in chunkSizes {
      let pieces = Array(part.decodedChunks(maximumChunkSize: size))
      #expect(pieces.reduce(Data(), +) == whole, "\(label), pieces of \(size)")
      #expect(pieces.allSatisfy { !$0.isEmpty }, "\(label), pieces of \(size)")
    }
  }

  @Test func base64PiecesJoinToTheWhole() throws {
    let bytes = Data((0..<3_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 / 256) })
    let encoded = bytes.base64EncodedString(options: [
      .lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed,
    ])
    let part = try Self.part(encoded, encoding: "base64")
    #expect(part.decodedData() == bytes)
    Self.check(part, "base64")
    // Noise, padding in the middle (chunks joined), and a group cut short at the end.
    Self.check(try Self.part("QU*JD\r\nRA==RUZH  SA=\r\nSUp", encoding: "base64"), "odd base64")
    for size in Self.chunkSizes where size >= 3 {
      let pieces = Array(part.decodedChunks(maximumChunkSize: size))
      #expect(pieces.allSatisfy { $0.count <= size }, "pieces of \(size)")
    }
  }

  @Test func quotedPrintablePiecesJoinToTheWhole() throws {
    let samples = [
      "caf=C3=A9 au lait=\r\n continued  \r\nnext line\t \r\nend=",
      "a=3D=3d=\r\n=\nb =\t \r\nc==41= =4",
      String(repeating: "x", count: 500) + "=41" + String(repeating: " ", count: 300) + "y",
      String(repeating: "=", count: 200) + String(repeating: " \t", count: 100) + "=\r\n",
      String(repeating: "=4", count: 150) + "\r\n" + String(repeating: "= ", count: 150),
    ]
    for (index, sample) in samples.enumerated() {
      Self.check(try Self.part(sample, encoding: "quoted-printable"), "sample \(index)")
    }
  }

  /// Random sequences of what quoted-printable decoding looks ahead at.
  @Test func randomQuotedPrintablePiecesJoinToTheWhole() throws {
    let pieces = ["=", " ", "\t", "\r", "\n", "\r\n", "A", "f", "3", "=41", "=\r\n", "=\n", "é"]
    var generator = SeededGenerator(seed: 0xC0DE)
    for round in 0..<200 {
      var sample = ""
      for _ in 0..<Int.random(in: 1...80, using: &generator) {
        sample += pieces.randomElement(using: &generator)!
      }
      Self.check(try Self.part(sample, encoding: "quoted-printable"), "round \(round): \(sample)")
    }
  }

  @Test func otherEncodingsArePassedThrough() throws {
    for encoding in ["7bit", "8bit", "binary", "x-unknown"] {
      let part = try Self.part("line one\r\nline two", encoding: encoding)
      #expect(part.decodedData() == Data("line one\r\nline two".utf8))
      Self.check(part, encoding)
    }
  }

  @Test func anEmptyPartHasNoPieces() throws {
    let part = try Self.part("", encoding: "base64")
    #expect(Array(part.decodedChunks()).isEmpty)
  }
}

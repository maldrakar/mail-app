import Foundation
import MailModel
import Testing

@testable import MailContent

/// A message written to memory with a seeded random source, and read back by the parser.
struct WrittenAndRead {
  var data: Data
  var result: WrittenMessage
  var parsed: ReadableMessage

  var string: String { String(decoding: data, as: UTF8.self) }

  /// The header block's lines, without their CRLF.
  var headerLines: [String] {
    let header = string.components(separatedBy: "\r\n\r\n").first ?? ""
    return header.components(separatedBy: "\r\n")
  }

  /// The raw lines of the first field named `name` (any case): its first line and its
  /// continuation lines.
  func fieldLines(_ name: String) -> [String] {
    var result: [String] = []
    for line in headerLines {
      if !result.isEmpty {
        guard line.hasPrefix(" ") || line.hasPrefix("\t") else { break }
        result.append(line)
      } else if line.lowercased().hasPrefix(name.lowercased() + ":") {
        result.append(line)
      }
    }
    return result
  }
}

enum WriterTest {
  static let date = Date(timeIntervalSince1970: 1_780_000_000)
  static let alice = EmailAddress(name: "Alice Example", address: "alice@example.com")
  static let bob = EmailAddress(address: "bob@example.org")

  static func message(
    from: EmailAddress = alice, to: [EmailAddress] = [bob], cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [], subject: String = "Hello", messageID: String? = nil,
    inReplyTo: [String] = [], references: [String] = [], text: String = "Hi.\n",
    attachments: [OutgoingAttachment] = []
  ) -> OutgoingMessage {
    OutgoingMessage(
      from: from, to: to, cc: cc, bcc: bcc, subject: subject, date: date, messageID: messageID,
      inReplyTo: inReplyTo, references: references, text: text, attachments: attachments)
  }

  /// Writes `message` and reads it back, after checking what every written message must be.
  static func write(
    _ message: OutgoingMessage, options: MessageWriter.Options = .init(), seed: UInt64 = 7,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> WrittenAndRead {
    var sink = DataMessageSink()
    var random = SeededGenerator(seed: seed)
    let result = try MessageWriter(options: options).write(message, to: &sink, random: &random)
    checkWellFormed(sink.data, result, sourceLocation: sourceLocation)
    return WrittenAndRead(data: sink.data, result: result, parsed: MessageParser().parse(sink.data))
  }

  /// Every line ends with CRLF (no bare CR or LF anywhere), no line passes 998 bytes, the
  /// result's size and 8-bit flag are true, and no field names the app or the machine.
  static func checkWellFormed(
    _ data: Data, _ result: WrittenMessage, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let bytes = [UInt8](data)
    var bareBreak = false
    var longest = 0
    var length = 0
    for (index, byte) in bytes.enumerated() {
      if byte == 0x0A {
        if index == 0 || bytes[index - 1] != 0x0D { bareBreak = true }
        length = 0
      } else if byte == 0x0D {
        if index + 1 >= bytes.count || bytes[index + 1] != 0x0A { bareBreak = true }
      } else {
        length += 1
        longest = max(longest, length)
      }
    }
    #expect(!bareBreak, "a bare CR or LF", sourceLocation: sourceLocation)
    #expect(bytes.suffix(2) == [0x0D, 0x0A], "ends with CRLF", sourceLocation: sourceLocation)
    #expect(longest <= 998, "a line of \(longest) bytes", sourceLocation: sourceLocation)
    #expect(result.byteCount == Int64(data.count), sourceLocation: sourceLocation)
    #expect(
      result.contains8BitBytes == bytes.contains { $0 >= 0x80 }, sourceLocation: sourceLocation)
    let parsed = MessageParser().parse(data)
    let names = Set(parsed.headerFields.map { $0.name.lowercased() })
    for name in ["user-agent", "x-mailer", "x-originating-ip", "organization", "received"] {
      #expect(!names.contains(name), "\(name) written", sourceLocation: sourceLocation)
    }
    #expect(parsed.problems.isEmpty, sourceLocation: sourceLocation)
  }

  /// What the parser gives for `text` written: line breaks as LF, a final one added.
  static func readBack(_ text: String) -> String {
    var result = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    if !result.isEmpty, !result.hasSuffix("\n") { result += "\n" }
    return result
  }

  /// Checks that the parser gives back the message's header values, text and attachments.
  static func expectRoundTrip(
    _ message: OutgoingMessage, _ read: WrittenAndRead, text: String? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    func cleaned(_ address: EmailAddress) -> EmailAddress {
      let name = address.name?.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
      return EmailAddress(name: name?.isEmpty == false ? name : nil, address: address.address)
    }
    let parsed = read.parsed
    #expect(
      parsed.subject == message.subject.trimmingCharacters(in: CharacterSet(charactersIn: " \t")),
      sourceLocation: sourceLocation)
    #expect(parsed.from == [cleaned(message.from)], sourceLocation: sourceLocation)
    #expect(parsed.to == message.to.map(cleaned), sourceLocation: sourceLocation)
    #expect(parsed.cc == message.cc.map(cleaned), sourceLocation: sourceLocation)
    #expect(parsed.messageID == read.result.messageID, sourceLocation: sourceLocation)
    #expect(
      parsed.date == Date(timeIntervalSince1970: message.date.timeIntervalSince1970.rounded(.down)),
      sourceLocation: sourceLocation)
    #expect(parsed.html == nil, sourceLocation: sourceLocation)
    #expect(
      parsed.plainText == (text ?? readBack(message.text)), sourceLocation: sourceLocation)
    #expect(
      parsed.attachments.count == message.attachments.count, sourceLocation: sourceLocation)
    for (part, attachment) in zip(parsed.attachments, message.attachments) {
      let name = attachment.fileName.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
      #expect(part.fileName == (name.isEmpty ? nil : name), sourceLocation: sourceLocation)
      #expect(part.mediaType == attachment.mediaType.lowercased(), sourceLocation: sourceLocation)
      #expect(part.disposition == "attachment", sourceLocation: sourceLocation)
      #expect(part.transferEncoding == .base64, sourceLocation: sourceLocation)
      let expected: Data
      switch attachment.source {
      case .data(let data): expected = data
      case .file(let url): expected = (try? Data(contentsOf: url)) ?? Data([0])
      }
      #expect(part.decodedData() == expected, sourceLocation: sourceLocation)
    }
  }

  /// The encoded-words of a raw header text, in order.
  static func encodedWords(_ text: String) -> [String] {
    var words: [String] = []
    var rest = text[...]
    while let start = rest.range(of: "=?") {
      // charset ? encoding ? text ?=
      let afterStart = rest[start.upperBound...]
      guard let firstQ = afterStart.firstIndex(of: "?") else { break }
      let afterCharset = afterStart[afterStart.index(after: firstQ)...]
      guard afterCharset.count > 2 else { break }
      let textStart = afterCharset.index(afterCharset.startIndex, offsetBy: 2)
      guard let end = afterCharset[textStart...].range(of: "?=") else { break }
      words.append(String(rest[start.lowerBound..<end.upperBound]))
      rest = rest[end.upperBound...]
    }
    return words
  }

  /// A new directory in the system's temporary directory; the caller removes it.
  static func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MessageWriterTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
  }
}

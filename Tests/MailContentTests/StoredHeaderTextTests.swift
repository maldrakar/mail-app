import Foundation
import MailModel
import Testing

@testable import MailContent

/// Stored header text: the encoded-words sync kept as written, decoded when shown.
@Suite struct StoredHeaderTextTests {
  /// Knows one charset, `x-upper`: ASCII, upper-cased.
  struct Upper: CharsetDecoder {
    func decode(_ bytes: [UInt8], charset: String) -> String? {
      charset.lowercased() == "x-upper" ? String(decoding: bytes, as: UTF8.self).uppercased() : nil
    }
  }

  private func decode(_ text: String) -> String {
    StoredHeaderText.decode(text, additionalCharsets: Upper(), limit: StoredHeaderText.subjectLimit)
  }

  /// Like ``Upper``, and counts the bytes it is given.
  final class Counting: CharsetDecoder, @unchecked Sendable {
    private let lock = NSLock()
    private var counted = 0
    var bytes: Int { lock.withLock { counted } }

    func decode(_ bytes: [UInt8], charset: String) -> String? {
      lock.withLock { counted += bytes.count }
      return Upper().decode(bytes, charset: charset)
    }
  }

  /// A header as long as the sender likes costs no more than its first ``subjectLimit`` bytes;
  /// the rest is kept as written.
  @Test func onlyABoundedPrefixIsDecoded() {
    let word = "=?x-upper?q?abcdefgh?= "
    let text = String(repeating: word, count: 1_000_000 / word.utf8.count)
    let counting = Counting()
    let decoded = StoredHeaderText.decode(
      text, additionalCharsets: counting, limit: StoredHeaderText.subjectLimit)
    #expect(counting.bytes > 0)
    #expect(counting.bytes <= StoredHeaderText.subjectLimit)
    // The words before the last white space within the limit are decoded (and joined, as
    // adjacent words are); from that white space on, the text is as written.
    let whole = (StoredHeaderText.subjectLimit + 1) / word.utf8.count
    let cut = whole * word.utf8.count - 1
    #expect(
      decoded
        == String(repeating: "ABCDEFGH", count: whole) + String(text.utf8.dropFirst(cut))!)

    // A word cut by the limit stays as written, and so does a single word longer than it.
    #expect(
      StoredHeaderText.decode(
        "=?x-upper?q?ab?= =?x-upper?q?cd?=", additionalCharsets: Upper(), limit: 20)
        == "AB =?x-upper?q?cd?=")
    let long = "=?x-upper?q?" + String(repeating: "a", count: 1_000_000) + "?="
    let untouched = Counting()
    #expect(
      StoredHeaderText.decode(
        long, additionalCharsets: untouched, limit: StoredHeaderText.subjectLimit)
        == long)
    #expect(untouched.bytes == 0)
  }

  @Test func wordsInOtherCharsetsAreDecoded() {
    #expect(decode("=?x-upper?q?abc?=") == "ABC")
    #expect(decode("Re: =?x-upper?B?YWJj?= now") == "Re: ABC now")
    #expect(decode("=?x-upper?q?a?= =?x-upper?q?b?=") == "AB")
    #expect(decode("=?X-UPPER?Q?a_b?=") == "A B")
  }

  @Test func builtInWordsAndOtherTextAreLeftAlone() {
    // A word in a built-in charset that is still raw was invalid at sync: it stays so.
    #expect(decode("=?utf-8?B?/w==?=") == "=?utf-8?B?/w==?=")
    #expect(decode("=?utf-8?B?/w==?= =?x-upper?q?ab?=") == "=?utf-8?B?/w==?= AB")
    // Text that sync decoded, even when it looks like a word in a built-in charset.
    #expect(decode("=?utf-8?q?caf=C3=A9?=") == "=?utf-8?q?caf=C3=A9?=")
    #expect(decode("café 日本 = ? =?") == "café 日本 = ? =?")
    #expect(decode("") == "")
    // Charsets the decoder does not know, and malformed words.
    #expect(decode("=?x-nope?q?abc?=") == "=?x-nope?q?abc?=")
    #expect(decode("=?x-upper?x?abc?=") == "=?x-upper?x?abc?=")
    // No decoder: as stored.
    #expect(
      StoredHeaderText.decode("=?x-upper?q?abc?=", additionalCharsets: nil, limit: 100)
        == "=?x-upper?q?abc?=")
  }

  /// The two ways decoding stored text differs from decoding the raw header (documented on
  /// ``StoredHeaderText``), pinned so that a change to either is seen.
  @Test func knownDifferencesFromTheRawHeader() {
    // A word in a built-in charset whose text is a word in another: decoded again here.
    let raw = "=?utf-8?q?=3D=3Fx-upper=3Fq=3Fab=3F=3D?="
    let stored = HeaderText.decode(Array(raw.utf8))
    #expect(stored == "=?x-upper?q?ab?=")
    #expect(HeaderText.decode(Array(raw.utf8), additional: Upper()) == "=?x-upper?q?ab?=")
    #expect(decode(stored) == "AB")
    // White space between a built-in word and another: dropped from the raw header, kept here.
    let pair = "=?utf-8?q?a?= =?x-upper?q?b?="
    #expect(HeaderText.decode(Array(pair.utf8), additional: Upper()) == "aB")
    #expect(decode(HeaderText.decode(Array(pair.utf8))) == "a B")
  }

  @Test func aHeadersSubjectAndNamesAreDecoded() {
    let word = "=?x-upper?q?name?="
    let header = MessageHeader(
      uid: 7, subject: "=?x-upper?q?subject?=",
      from: [EmailAddress(name: word, address: "from@example.test")],
      to: [
        EmailAddress(name: word, address: "to@example.test"),
        EmailAddress(name: nil, address: "=?x-upper?q?kept?=@example.test"),
      ],
      cc: [EmailAddress(name: word, address: "cc@example.test")],
      bcc: [EmailAddress(name: word, address: "bcc@example.test")],
      replyTo: [EmailAddress(name: word, address: "reply@example.test")],
      receivedDate: Date(timeIntervalSince1970: 0))
    let decoded = StoredHeaderText.decode(header, additionalCharsets: Upper())
    #expect(decoded.subject == "SUBJECT")
    for addresses in [decoded.from, [decoded.to[0]], decoded.cc, decoded.bcc, decoded.replyTo] {
      #expect(addresses.map(\.name) == ["NAME"])
    }
    // Addresses are never touched, nor anything else in the header.
    #expect(decoded.to[1] == header.to[1])
    #expect(decoded.uid == 7)
    #expect(StoredHeaderText.decode(header, additionalCharsets: nil) == header)
  }
}

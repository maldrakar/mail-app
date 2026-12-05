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
    StoredHeaderText.decode(text, additionalCharsets: Upper())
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
      StoredHeaderText.decode("=?x-upper?q?abc?=", additionalCharsets: nil) == "=?x-upper?q?abc?=")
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

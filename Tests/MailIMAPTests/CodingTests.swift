import Foundation
import MailModel
import Testing

@testable import MailIMAP

@Suite struct ModifiedUTF7Tests {
  static let vectors: [(String, String)] = [
    ("Входящие/Тест & Co", "&BBIERQQ+BDQETwRJBDgENQ-/&BCIENQRBBEI- &- Co"),
    ("Отправленные", "&BB4EQgQ,BEAEMAQyBDsENQQ9BD0ESwQ1-"),
    ("Ünïcødé 日本", "&ANw-n&AO8-c&APg-d&AOk- &ZeVnLA-"),
    ("INBOX", "INBOX"),
  ]

  @Test(arguments: 0..<vectors.count) func encodesAndDecodes(index: Int) {
    let (text, encoded) = Self.vectors[index]
    #expect(ModifiedUTF7.encode(text) == Array(encoded.utf8))
    #expect(ModifiedUTF7.decode(Array(encoded.utf8)) == text)
  }

  @Test func invalidNamesFallBackToUTF8() {
    #expect(ModifiedUTF7.decode(Array("&unterminated".utf8)) == nil)
    #expect(ModifiedUTF7.decode(Array("&AGE-".utf8)) == nil)  // encodes ASCII "a"
    #expect(ModifiedUTF7.decodeLeniently(Array("Папка".utf8)) == "Папка")
  }
}

@Suite struct MessageDateTests {
  private func date(_ text: String) -> Date? { MessageDate.parse(text) }

  @Test func parsesRFC5322Dates() {
    let expected = Date(timeIntervalSince1970: 1_780_056_000)  // 2026-05-29 12:00:00 UTC
    #expect(date("Fri, 29 May 2026 12:00:00 +0000") == expected)
    #expect(date("29 May 2026 15:00:00 +0300") == expected)
    #expect(date("Fri, 29 May 2026 08:00:00 -0400 (EDT)") == expected)
    #expect(date("Fri, 29 May 2026 12:00 GMT") == expected)
    #expect(date("Fri, 29 May 26 12:00:00 UT") == expected)
    #expect(date("Fri,29 May 2026 12:00:00 +0000") == expected)
  }

  @Test func unreadableDatesAreNil() {
    #expect(date("") == nil)
    #expect(date("yesterday") == nil)
    #expect(date("32 May 2026 12:00:00 +0000") == nil)
    #expect(date("29 Foo 2026 12:00:00 +0000") == nil)
  }

  @Test func civilDaysMatchKnownValues() {
    #expect(MessageDate.daysFromCivil(year: 1970, month: 1, day: 1) == 0)
    #expect(MessageDate.daysFromCivil(year: 2000, month: 3, day: 1) == 11_017)
    #expect(MessageDate.daysFromCivil(year: 1969, month: 12, day: 31) == -1)
  }
}

@Suite struct UIDRangeBuilderTests {
  @Test func mergesAscendingAndOutOfOrderInput() {
    var builder = UIDRangeBuilder()
    for uid: UInt32 in [1, 2, 3, 5, 6, 9] { builder.insert(uid...uid) }
    #expect(builder.ranges == [1...3, 5...6, 9...9])
    builder.insert(4...4)
    builder.insert(10...12)
    builder.insert(7...7)
    #expect(builder.ranges == [1...7, 9...12])
    builder.insert(UInt32.max...UInt32.max)
    #expect(builder.ranges == [1...7, 9...12, UInt32.max...UInt32.max])
  }
}

@Suite struct SASLTests {
  @Test func plainIsNulSeparated() {
    var expected: [UInt8] = [0]
    expected += Array("alice".utf8)
    expected.append(0)
    expected += Array("pässword".utf8)
    #expect(SASL.plain(username: "alice", password: "pässword") == expected)
  }

  @Test func xoauth2MatchesGooglesFormat() {
    let bytes = SASL.xoauth2(
      username: "someuser@example.com", accessToken: "ya29.vF9dft4qmTc2Nvb3RlckBhdHRhdmlzdGEuY29tCg"
    )
    // The example from Google's XOAUTH2 documentation.
    #expect(
      Base64.encode(bytes)
        == "dXNlcj1zb21ldXNlckBleGFtcGxlLmNvbQFhdXRoPUJlYXJlciB5YTI5LnZGOWRmdDRxbVRjMk52YjNSbGNrQmhkSFJoZG1semRHRXVZMjl0Q2cBAQ=="
    )
  }

  @Test func oauthBearerMatchesRFC7628() {
    let bytes = SASL.oauthBearer(
      username: "user@example.com", accessToken: "vF9dft4qmTc2Nvb3RlckBhbHRhdmlzdGEuY29tCg==",
      host: "server.example.com", port: 143)
    // RFC 7628 section 4.1, with the authorization identity filled in.
    let expected =
      "n,a=user@example.com,\u{1}host=server.example.com\u{1}port=143\u{1}"
      + "auth=Bearer vF9dft4qmTc2Nvb3RlckBhbHRhdmlzdGEuY29tCg==\u{1}\u{1}"
    #expect(bytes == Array(expected.utf8))
    #expect(
      SASL.oauthBearer(username: "a,b=c", accessToken: "t", host: "h", port: 1)
        .starts(with: Array("n,a=a=2Cb=3Dc,".utf8)))
  }
}

@Suite struct MIMEStructureTests {
  @Test func roundTripsThroughTheBlob() throws {
    var root = MIMEPart(type: "multipart", subtype: "mixed")
    var text = MIMEPart(type: "text", subtype: "plain")
    text.parameters = [.init(name: "charset", value: "utf-8")]
    text.size = 12
    text.lines = 1
    var attachment = MIMEPart(type: "application", subtype: "pdf")
    attachment.disposition = "attachment"
    attachment.dispositionParameters = [.init(name: "filename", value: "Отчёт.pdf")]
    root.parts = [text, attachment]
    let structure = MIMEStructure(root: root)
    let blob = structure.encoded()
    #expect(String(decoding: blob, as: UTF8.self).hasPrefix("{\"root\":"))
    #expect(MIMEStructure(encoded: blob) == structure)
    #expect(MIMEStructure(encoded: Data("{\"v\":2,\"root\":{}}".utf8)) == nil)
  }
}

@Suite struct ConfigurationTests {
  @Test func plaintextIsRefusedOutsideLoopback() async {
    for host in ["imap.example.com", "10.0.0.1", "128.0.0.1"] {
      let configuration = IMAPConfiguration(
        host: host, port: 143, security: .plaintextLoopbackOnlyForTesting)
      await #expect(throws: IMAPError.self) { try await IMAPConnection.connect(configuration) }
      #expect(throws: IMAPError.self) { try configuration.validate() }
    }
    for host in ["127.0.0.1", "localhost", "::1", "127.1.2.3"] {
      let configuration = IMAPConfiguration(
        host: host, port: 143, security: .plaintextLoopbackOnlyForTesting)
      #expect(throws: Never.self) { try configuration.validate() }
    }
  }

  @Test func responseLimitHasAFloor() {
    let configuration = IMAPConfiguration(
      host: "h", port: 993, security: .tls(.init()), maximumResponseSize: 10)
    #expect(configuration.effectiveResponseSizeLimit == IMAPConfiguration.minimumResponseSizeLimit)
  }

  @Test func credentialsDoNotPrintSecrets() {
    let credentials = IMAPCredentials.password(username: "alice", password: "hunter2")
    #expect(!String(describing: credentials).contains("hunter2"))
    #expect(!String(reflecting: credentials).contains("hunter2"))
    let token = IMAPCredentials.oauth2(username: "alice", accessToken: "ya29.secret")
    #expect(!"\(token)".contains("ya29"))
  }
}

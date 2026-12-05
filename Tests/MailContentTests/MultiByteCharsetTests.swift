import Foundation
import Testing

@testable import MailContent

/// What the parser does today with the multi-byte charsets its built-in tables lack, when no
/// additional decoder is given (as on Linux, where none exists yet; 0021's open point). The
/// outcome is the same on every platform, since only the built-in tables are used: the body is
/// read as UTF-8 when valid, otherwise as Windows-1252, and the charset is reported; an
/// encoded-word in such a charset stays as written. The Linux CI job runs these too, so a change
/// in that outcome on either platform shows up as a failure. Samples made with Python's codecs.
@Suite struct MultiByteCharsetTests {
  /// A message in `charset`, its body and Subject both carrying `bytes`.
  private func parse(charset: String, bytes: [UInt8]) -> ReadableMessage {
    var data = Data(
      ("Subject: =?\(charset)?B?\(Base64.encode(bytes))?=\r\n"
        + "Content-Type: text/plain; charset=\(charset)\r\n"
        + "Content-Transfer-Encoding: 8bit\r\n\r\n").utf8)
    data.append(contentsOf: bytes)
    return MessageParser().parse(data)
  }

  private func expectFallback(
    charset: String, bytes: [UInt8], text: String, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let parsed = parse(charset: charset, bytes: bytes)
    #expect(parsed.plainText == text, sourceLocation: sourceLocation)
    #expect(parsed.problems == [.unknownCharset(charset)], sourceLocation: sourceLocation)
    #expect(
      parsed.subject == "=?\(charset)?B?\(Base64.encode(bytes))?=", sourceLocation: sourceLocation)
  }

  @Test func iso2022JPIsShownWithItsEscapeSequences() {
    // "日本語のテキスト": seven-bit, so valid UTF-8, shown with the ESC characters it holds.
    expectFallback(
      charset: "ISO-2022-JP",
      bytes: [
        27, 36, 66, 70, 124, 75, 92, 56, 108, 36, 78, 37, 70, 37, 45, 37, 57, 37, 72, 27, 40, 66,
      ],
      text: "\u{1B}$BF|K\\8l$N%F%-%9%H\u{1B}(B")
  }

  @Test func shiftJISIsShownAsWindows1252() {
    // "日本語のテキスト"
    expectFallback(
      charset: "Shift_JIS",
      bytes: [147, 250, 150, 123, 140, 234, 130, 204, 131, 101, 131, 76, 131, 88, 131, 103],
      text: "“ú–{Œê‚ÌƒeƒLƒXƒg")
  }

  @Test func gb18030IsShownAsWindows1252() {
    // "中文文本"
    expectFallback(
      charset: "GB18030", bytes: [214, 208, 206, 196, 206, 196, 177, 190], text: "ÖÐÎÄÎÄ±¾")
  }

  @Test func big5IsShownAsWindows1252() {
    // "中文文本"
    expectFallback(
      charset: "Big5", bytes: [164, 164, 164, 229, 164, 229, 165, 187], text: "¤¤¤å¤å¥»")
  }

  @Test func eucKRIsShownAsWindows1252() {
    // "한국어 텍스트"
    expectFallback(
      charset: "EUC-KR",
      bytes: [199, 209, 177, 185, 190, 238, 32, 197, 216, 189, 186, 198, 174],
      text: "ÇÑ±¹¾î ÅØ½ºÆ®")
  }
}

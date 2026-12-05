import Foundation
import Testing

@testable import MailModel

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

  /// A blob written by the code before the structure moved from the IMAP module to the model
  /// (captured from that code): the stored form must not change, so it still decodes, and the
  /// same structure encodes to the same bytes.
  @Test func decodesABlobWrittenBeforeTheMove() throws {
    // An array, not one `+` chain: newer compilers give up type-checking the long chain.
    let json: [String] = [
      #"{"root":{"parameters":[{"name":"boundary","value":"b1\/x"}],"#,
      #""parts":[{"encoding":"quoted-printable","languages":["ru","en"],"lines":4,"#,
      #""parameters":[{"name":"charset","value":"utf-8"},{"name":"format","#,
      #""value":"flowed"}],"size":120,"subtype":"plain","type":"text"},"#,
      #"{"description":"Отчёт \"Q1\"","disposition":"attachment","#,
      #""dispositionParameters":[{"name":"filename","value":"Отчёт.pdf"}],"#,
      #""encoding":"base64","id":"<a1@x.test>","location":"https:\/\/x.test\/a\/b","#,
      #""md5":"Q2hlY2sgSW50ZWdyaXR5IQ==","size":4096,"subtype":"pdf","#,
      #""type":"application"},{"lines":10,"parts":[{"subtype":"html","type":"text"}],"#,
      #""size":300,"subtype":"rfc822","type":"message"}],"subtype":"mixed","#,
      #""type":"multipart"},"v":1}"#,
    ]
    let blob = Data(json.joined().utf8)
    var root = MIMEPart(type: "multipart", subtype: "mixed")
    root.parameters = [.init(name: "boundary", value: "b1/x")]
    var text = MIMEPart(type: "text", subtype: "plain")
    text.parameters = [
      .init(name: "charset", value: "utf-8"), .init(name: "format", value: "flowed"),
    ]
    text.encoding = "quoted-printable"
    text.size = 120
    text.lines = 4
    text.languages = ["ru", "en"]
    var attachment = MIMEPart(type: "application", subtype: "pdf")
    attachment.id = "<a1@x.test>"
    attachment.description = "Отчёт \"Q1\""
    attachment.encoding = "base64"
    attachment.size = 4096
    attachment.md5 = "Q2hlY2sgSW50ZWdyaXR5IQ=="
    attachment.disposition = "attachment"
    attachment.dispositionParameters = [.init(name: "filename", value: "Отчёт.pdf")]
    attachment.location = "https://x.test/a/b"
    var message = MIMEPart(type: "message", subtype: "rfc822")
    message.size = 300
    message.lines = 10
    message.parts = [MIMEPart(type: "text", subtype: "html")]
    root.parts = [text, attachment, message]
    let expected = MIMEStructure(root: root)
    #expect(try #require(MIMEStructure(encoded: blob)) == expected)
    #expect(expected.encoded() == blob)
  }
}

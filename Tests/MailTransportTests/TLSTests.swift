import MailTransportTestSupport
import NIOSSL
import Testing

@testable import MailTransport

/// Reading and matching the names in a certificate, with certificates made for the tests (see
/// TestCertificates.swift in MailTransportTestSupport).
@Suite(.timeLimit(.minutes(5))) struct TLSIdentityTests {
  @Test func certificateDNSNamesAreRead() throws {
    func names(_ pem: String) throws -> [String] {
      let certificate = try NIOSSLCertificate(bytes: Array(pem.utf8), format: .pem)
      return try CertificateNames(der: certificate.toDERBytes()).dnsNames
    }
    #expect(try names(TestCertificates.dnsAndIP) == ["mail.example.test"])
    #expect(try names(TestCertificates.ipOnly) == [])
    #expect(try names(TestCertificates.wildcard) == ["*.example.test"])
    #expect(try names(TestCertificates.caPEM) == [])
  }

  @Test func namesMatchExactlyOrByOneWildcardLabel() {
    let matches: [(String, String, Bool)] = [
      ("mail.example.com", "mail.example.com", true),
      ("Mail.Example.COM", "mail.example.com.", true),
      ("mail.example.com", "imap.example.com", false),
      ("*.example.com", "mail.example.com", true),
      ("*.example.com", "example.com", false),
      ("*.example.com", "a.mail.example.com", false),
      ("*.example.com", ".example.com", false),
      ("*.com", "example.com", false),
      ("m*.example.com", "mail.example.com", false),
      ("mail.*.com", "mail.example.com", false),
      ("*.*.example.com", "a.b.example.com", false),
      ("", "", false),
    ]
    for (pattern, name, expected) in matches {
      #expect(
        CertificateNames.matches(pattern: pattern, name: name) == expected, "\(pattern) vs \(name)")
    }
  }
}

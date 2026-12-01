import Foundation
import NIOCore
import NIOSSL
import Testing

@testable import MailIMAP

/// Server identity checks against a TLS server on 127.0.0.1 with certificates made for the
/// tests (see TestCertificates.swift).
@Suite(.timeLimit(.minutes(1))) struct TLSIdentityTests {
  struct Case: Sendable, CustomTestStringConvertible {
    var certificate: String
    var certificateName: String
    var host: String
    var serverName: String?
    var accepted: Bool

    var testDescription: String {
      "\(certificateName) via \(host)\(serverName.map { " as \($0)" } ?? "") → "
        + (accepted ? "accepted" : "refused")
    }
  }

  static let cases: [Case] = [
    // A DNS name to verify needs a matching DNS entry.
    Case(
      certificate: TestCertificates.dnsOnly, certificateName: "DNS only", host: "127.0.0.1",
      serverName: "mail.example.test", accepted: true),
    Case(
      certificate: TestCertificates.dnsAndIP, certificateName: "DNS and IP", host: "127.0.0.1",
      serverName: "mail.example.test", accepted: true),
    Case(
      certificate: TestCertificates.wildcard, certificateName: "*.example.test", host: "127.0.0.1",
      serverName: "mail.example.test", accepted: true),
    Case(
      certificate: TestCertificates.dnsAndIP, certificateName: "DNS and IP", host: "127.0.0.1",
      serverName: "MAIL.Example.Test.", accepted: true),
    // An IP entry equal to the connected address does not stand in for the DNS name (swift-nio-ssl
    // alone accepts these two).
    Case(
      certificate: TestCertificates.ipOnly, certificateName: "IP only", host: "127.0.0.1",
      serverName: "mail.example.test", accepted: false),
    Case(
      certificate: TestCertificates.wrongDNSAndIP, certificateName: "other DNS name and IP",
      host: "127.0.0.1", serverName: "mail.example.test", accepted: false),
    Case(
      certificate: TestCertificates.ipOnly, certificateName: "IP only", host: "localhost",
      serverName: nil,
      accepted: false),
    // The wildcard covers exactly one label.
    Case(
      certificate: TestCertificates.wildcard, certificateName: "*.example.test", host: "127.0.0.1",
      serverName: "a.mail.example.test", accepted: false),
    Case(
      certificate: TestCertificates.wildcard, certificateName: "*.example.test", host: "127.0.0.1",
      serverName: "example.test", accepted: false),
    // Connecting by IP address: the certificate's IP entry is what counts.
    Case(
      certificate: TestCertificates.ipOnly, certificateName: "IP only", host: "127.0.0.1",
      serverName: nil,
      accepted: true),
    Case(
      certificate: TestCertificates.dnsOnly, certificateName: "DNS only", host: "127.0.0.1",
      serverName: nil,
      accepted: false),
    // A chain to an untrusted root fails whatever the names.
    Case(
      certificate: TestCertificates.untrusted, certificateName: "untrusted CA", host: "127.0.0.1",
      serverName: "mail.example.test", accepted: false),
  ]

  @Test(arguments: cases) func serverIdentity(_ test: Case) async throws {
    let context = try Self.serverContext(test.certificate)
    let server = try await ScriptedServer.start(tls: context) { session in
      try? await session.greet()
      try? await session.drain()
    }
    defer { server.stop() }
    let configuration = IMAPConfiguration(
      host: test.host, port: server.port,
      security: .tls(
        .init(
          trustRoots: .pemCertificates(Data(TestCertificates.caPEM.utf8)),
          serverName: test.serverName)),
      connectTimeout: .seconds(60))
    if test.accepted {
      let connection = try await IMAPConnection.connect(configuration)
      #expect(await connection.capabilities.contains("IMAP4REV1"))
      await connection.close()
    } else {
      await #expect {
        try await IMAPConnection.connect(configuration)
      } throws: { error in
        guard case IMAPError.tlsHandshakeFailed = error else { return false }
        return true
      }
    }
  }

  static func serverContext(_ certificatePEM: String) throws -> NIOSSLContext {
    let configuration = TLSConfiguration.makeServerConfiguration(
      certificateChain: [
        .certificate(try NIOSSLCertificate(bytes: Array(certificatePEM.utf8), format: .pem))
      ],
      privateKey: .privateKey(
        try NIOSSLPrivateKey(bytes: Array(TestCertificates.serverKeyPEM.utf8), format: .pem)))
    return try NIOSSLContext(configuration: configuration)
  }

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

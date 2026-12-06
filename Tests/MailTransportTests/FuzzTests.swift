import MailTransportTestSupport
import NIOSSL
import Testing

@testable import MailTransport

/// Seeded fuzzing of the decoders of sender- and server-controlled text: each must return,
/// without trapping, a valid result. A few thousand cases each, in well under a second.
@Suite(.timeLimit(.minutes(1)))
struct FuzzTests {
  static let cases = 4_000

  /// A hostile certificate's DER (mutated test certificates, truncated, random bytes): read or
  /// refused with an error, never a crash.
  @Test func certificateNameParsing() throws {
    let valid = try [
      TestCertificates.dnsAndIP, TestCertificates.wildcard, TestCertificates.caPEM,
    ].map { try NIOSSLCertificate(bytes: Array($0.utf8), format: .pem).toDERBytes() }
    var generator = SeededGenerator(seed: 0xCE27_1F1C)
    for index in 0..<Self.cases {
      var der = valid[index % valid.count]
      switch index % 4 {
      case 0:
        for _ in 0..<Int.random(in: 1...8, using: &generator) {
          der[Int.random(in: 0..<der.count, using: &generator)] = UInt8.random(
            in: 0...255, using: &generator)
        }
      case 1:
        der = Array(der.prefix(Int.random(in: 0..<der.count, using: &generator)))
      case 2:
        let position = Int.random(in: 0..<der.count, using: &generator)
        der.insert(contentsOf: [0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF], at: position)
      default:
        der = (0..<Int.random(in: 0...300, using: &generator)).map { _ in
          UInt8.random(in: 0...255, using: &generator)
        }
      }
      if let names = try? CertificateNames(der: der) {
        for name in names.dnsNames {
          _ = CertificateNames.matches(pattern: name, name: "mail.example.test")
        }
      }
    }
    // Deeply nested sequences.
    let nested = Array(repeating: [UInt8]([0x30, 0x80]), count: 10_000).flatMap { $0 }
    #expect(throws: (any Error).self) { try CertificateNames(der: nested) }
  }
}

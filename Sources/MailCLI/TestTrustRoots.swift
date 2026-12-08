// For tests only, and compiled only into builds made with `-Xswiftc -DMAIL_APP_TEST_CREDENTIALS`
// (the integration tests and the speed measurement script, each into its own build path), like
// InsecureTestCredentialStore.swift. Normal builds, debug and release alike, trust only the
// system's certificate authorities: they contain neither this setting nor the name of its
// environment variable.
#if MAIL_APP_TEST_CREDENTIALS
  import Foundation
  import MailProviderIMAP

  /// Lets a test build of the client trust a test server's own certificate (the per-run one of
  /// scripts/mail-test-server.sh), so that it can sync over TLS without touching the Keychain or
  /// the system's trust settings.
  ///
  /// It adds a trust root; it never turns verification off: the certificate chain and the
  /// server's name are verified as always, against the given certificates instead of the
  /// system's.
  enum TestTrustRoots {
    /// The environment variable naming a PEM file of the certificates to trust.
    static let variable = "MAIL_APP_TEST_TRUST_ROOTS_FILE"

    /// The IMAP options for a run: the defaults, except that when ``variable`` is set, TLS to
    /// the incoming and outgoing servers trusts only the certificates in the file it names.
    /// Every such run prints a warning. A file that cannot be read counts as one without
    /// certificates, so every TLS connection fails; it never falls back to the system's.
    static func imapOptions(
      variables: [String: String], warn: @Sendable (String) -> Void
    ) -> IMAPProvider.Options {
      var options = IMAPProvider.Options()
      guard let path = variables[variable] else { return options }
      let pem = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
      options.trustRoots = .pemCertificates(pem)
      warn(
        "\(AppIdentity.name): WARNING: \(variable) is set: TLS trusts only the certificates in "
          + "\(TextWidth.sanitize(path))\(pem.isEmpty ? " (unreadable or empty)" : "") instead "
          + "of the system's (for tests only)\n")
      return options
    }
  }
#endif

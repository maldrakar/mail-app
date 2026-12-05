import MailContent

#if canImport(Darwin)
  import MailContentApple
#endif

/// The charsets the client decodes beyond the built-in tables (0021): Japanese, Chinese, Korean
/// and the other sets mail uses, in bodies and in headers.
enum AdditionalCharsets {
  /// The decoder for a real run.
  ///
  /// - On Apple platforms: the system's (`SystemCharsetDecoder`).
  /// - Elsewhere: none yet (the Linux decoder comes with the Linux stage, 0017 and 0021); only
  ///   the built-in tables are read.
  static var live: (any CharsetDecoder)? {
    #if canImport(Darwin)
      return SystemCharsetDecoder()
    #else
      return nil
    #endif
  }
}

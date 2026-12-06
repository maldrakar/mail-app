/// What a configured host name says about itself, without resolving it.
public enum HostAddress {
  /// Whether `host` is a loopback address: `localhost`, `::1` (also in brackets) or an IPv4
  /// address in 127.0.0.0/8. Plaintext connections are allowed only to these.
  public static func isLoopback(_ host: String) -> Bool {
    let lowered = host.lowercased()
    if lowered == "localhost" || lowered == "::1" || lowered == "[::1]" { return true }
    let parts = lowered.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
  }

  /// Whether `host` is an IP address literal (IPv4 dotted quad, or anything with a colon, as
  /// IPv6) rather than a DNS name.
  public static func isIPAddress(_ host: String) -> Bool {
    if host.contains(":") { return true }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
  }
}

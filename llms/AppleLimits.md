# Apple Platform Limits

What Gabriel does not get from the system, and what to do about it.

Gabriel talks to the network through BSD sockets, not through Apple's
networking stack. That keeps it transparent and portable, but it gets none of
the system's networking policy:

- **Background.** iOS suspends an app soon after it leaves the foreground,
  and its sockets stop. There are no background transfers like
  `URLSession` background sessions. Wrap work that must finish in
  `beginBackgroundTask` (about 30 seconds).
- **Cellular and VPN On Demand.** BSD sockets do not turn on the cellular
  radio or start a VPN On Demand connection by themselves.
- **Proxies.** The system proxy and PAC settings are not read.
- **Low Data Mode.** Constrained and expensive networks are not taken into
  account.
- **App Transport Security** does not apply. Certificates are checked
  through SecTrust, a CA file, and optional public-key pinning; see
  [Certificate Trust](https://sjapi.github.io/Gabriel/llms/CertificateTrust.md).
- **HTTP cache.** There is no `URLCache`; responses are not cached.
- **HTTP/3** is not built in. HTTPS requests use HTTP/2 when the server
  offers it, otherwise HTTP/1.1. `URLSession` can use HTTP/3 (QUIC).
- **App size.** curl, OpenSSL and nghttp2 are linked statically; check your
  release build.
- **App Review symbol scan.** Apple's private libraries use the same names as
  OpenSSL, curl and nghttp2 (for example `OPENSSL_cleanse`), and App Review
  flags such names as non-public symbols. Gabriel's copies are linked as
  hidden symbols, so the app does not export them, even when it is not
  stripped. Only the `gab_` C API is visible.
- **Export compliance.** The App Store asks about encryption. Standard HTTPS
  usually qualifies for the exemption.

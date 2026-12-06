# Certificate Trust

How Gabriel decides to trust a server, and how to pin or replace that decision.

## System trust

By default a server certificate is checked by the system, as Apple recommends
in TN3151: curl hands the server's certificate chain and host name to
`SecTrustEvaluateWithError`. OpenSSL carries no CA certificates of its own, so
Gabriel trusts what Safari and `URLSession` trust:

- roots that ship with iOS and macOS are trusted;
- a root CA installed by MDM is trusted, and so is one installed by the user
  in a profile, once it is turned on in Settings > General > About >
  Certificate Trust Settings (on macOS: the keychain trust settings);
- the host name must match the certificate, and an expired certificate fails.

Any failure throws an error of kind `.tls`. App Transport Security settings in
`Info.plist` do not apply to Gabriel.

## Pinning

``Gabriel/Configuration/pinnedPublicKey`` adds a check on top of trust: the
server's public key must match one of the SHA-256 hashes, or the request fails
with `.tls`. Pin more than one key, so that you can move to a new key without
locking out installed apps:

```swift
let api = Gabriel(baseURL: url) {
    $0.pinnedPublicKey = "sha256//<current key hash>;sha256//<next key hash>"
}
```

To get the hash of a server's key:

```text
openssl s_client -connect api.example.com:443 </dev/null 2>/dev/null |
  openssl x509 -pubkey -noout | openssl pkey -pubin -outform der |
  openssl dgst -sha256 -binary | base64
```

## Your own CA

``Gabriel/Configuration/caFile`` names a PEM file of CA certificates that
replaces the system trust store: only those CAs are trusted, and system and
user-installed roots are not. Use it for a test server or a private network,
together with pinning if you like:

```swift
let staging = Gabriel(baseURL: stagingURL) {
    $0.caFile = Bundle.main.path(forResource: "staging-ca", ofType: "pem")
}
```

In C the same settings are `gab_config.ca_file` and
`gab_config.pinned_public_key`.

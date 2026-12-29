# Security

## Reporting a vulnerability

Please report vulnerabilities privately, not in a public issue: use
[Report a vulnerability](https://github.com/sjapi/Gabriel/security/advisories/new)
on the repository's Security tab. If that is not available, open an issue that
asks for a private contact, without any details. Expect a first answer within a
week.

Vulnerabilities in curl, OpenSSL, nghttp2, ngtcp2 or nghttp3 themselves go to those projects:
[curl](https://curl.se/dev/vuln-disclosure.html),
[OpenSSL](https://openssl-library.org/policies/general/security-policy/),
[nghttp2](https://github.com/nghttp2/nghttp2/security),
[ngtcp2](https://github.com/ngtcp2/ngtcp2/security),
[nghttp3](https://github.com/ngtcp2/nghttp3/security).

## Supported versions

Only the latest release gets fixes.

## Vendored libraries

Gabriel builds curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 from the sources pinned in
[`deps.lock`](deps.lock). The [CVE check](.github/workflows/cve.yml) runs
every day and on every pull request that changes `deps.lock`: it looks up the
pinned commits in [OSV](https://osv.dev) and the versions in each project's own
advisories (curl's `vuln.json`, OpenSSL's CVE records, the GitHub advisories
of nghttp2, ngtcp2 and nghttp3), and opens an issue for each CVE it finds, with the version that
fixes it. CVEs that do not affect Gabriel are listed in
[`cve-reviewed.txt`](cve-reviewed.txt) with the reason. Run it locally with
`python3 scripts/check-cves.py`.

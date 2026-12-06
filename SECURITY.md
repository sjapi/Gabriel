# Security

## Reporting a vulnerability

Please report vulnerabilities privately, not in a public issue: use
[Report a vulnerability](https://github.com/sjapi/Gabriel/security/advisories/new)
on the repository's Security tab. If that is not available, open an issue that
asks for a private contact, without any details. Expect a first answer within a
week.

Vulnerabilities in curl, OpenSSL or nghttp2 themselves go to those projects:
[curl](https://curl.se/dev/vuln-disclosure.html),
[OpenSSL](https://openssl-library.org/policies/general/security-policy/),
[nghttp2](https://github.com/nghttp2/nghttp2/security).

## Supported versions

Only the latest release gets fixes.

## Vendored libraries

Gabriel builds curl, OpenSSL and nghttp2 from the sources pinned in
[`deps.lock`](deps.lock). The [CVE check](.github/workflows/cve.yml) runs
every day and on every pull request that changes `deps.lock`: it looks up the
pinned commits in [OSV](https://osv.dev) and the versions in each project's own
advisories (curl's `vuln.json`, OpenSSL's CVE records, nghttp2's GitHub
advisories), and opens an issue for each CVE it finds, with the version that
fixes it. Run it locally with `python3 scripts/check-cves.py`.

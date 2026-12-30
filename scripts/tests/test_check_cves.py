"""Tests for scripts/check-cves.py. They never touch the network: every HTTP
request is answered from fixtures/, recorded on 2026-12-07 and trimmed to the
fields the checker reads:

  osv/commit-<sha>.json      POST https://api.osv.dev/v1/query {"commit": sha}
  curl/vuln.json             https://curl.se/docs/vuln.json
  openssl/secjson.html       https://openssl-library.org/news/secjson/ (4 links kept)
  openssl/cve-*.json         https://openssl-library.org/news/secjson/cve-*.json
                             (cve-2026-72896.json, recorded on 2026-12-31, is not in the index)
  nghttp2/advisories.json    https://api.github.com/repos/nghttp2/nghttp2/security-advisories
  ngtcp2/advisories.json     https://api.github.com/repos/ngtcp2/ngtcp2/security-advisories
  nghttp3/advisories.json    https://api.github.com/repos/ngtcp2/nghttp3/security-advisories (none yet)

deps-current.lock is deps.lock at that date (curl 8.23.0, OpenSSL 4.1.1,
nghttp2 1.71.0, ngtcp2 1.26.0, nghttp3 1.19.0); deps-old.lock pins curl 8.11.0,
OpenSSL 3.0.0, nghttp2 1.50.0, ngtcp2 1.9.0.

Run: python3 -m unittest discover -s scripts/tests
"""
import importlib.util
import io
import json
import pathlib
import re
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
FIXTURES = HERE / "fixtures"
spec = importlib.util.spec_from_file_location("check_cves", HERE.parent / "check-cves.py")
cc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cc)

CURRENT = cc.parse_lock((FIXTURES / "deps-current.lock").read_text())
OLD = cc.parse_lock((FIXTURES / "deps-old.lock").read_text())


class FakeHttp:
    """Answers requests from fixtures. A route maps (method, url, body) to a
    fixture path, raw bytes, or an exception to raise. Unknown requests fail
    the test (AssertionError is never caught by the checker)."""

    def __init__(self, overrides=None):
        self.routes = {}
        for sha in [d.commit for d in CURRENT + OLD]:
            self.routes[("POST", cc.OSV_QUERY, json.dumps({"commit": sha}, sort_keys=True))] = f"osv/commit-{sha}.json"
        self.routes[("GET", cc.CURL_FEED, None)] = "curl/vuln.json"
        self.routes[("GET", cc.OPENSSL_INDEX, None)] = "openssl/secjson.html"
        for p in (FIXTURES / "openssl").glob("cve-*.json"):
            self.routes[("GET", cc.OPENSSL_INDEX + p.name, None)] = f"openssl/{p.name}"
        self.routes[("GET", cc.NGHTTP2_ADVISORIES, None)] = "nghttp2/advisories.json"
        self.routes[("GET", cc.NGTCP2_ADVISORIES, None)] = "ngtcp2/advisories.json"
        self.routes[("GET", cc.NGHTTP3_ADVISORIES, None)] = "nghttp3/advisories.json"
        self.routes.update(overrides or {})
        self.calls = []

    def request(self, method, url, body=None):
        key = (method, url, None if body is None else json.dumps(body, sort_keys=True))
        self.calls.append(key)
        if key not in self.routes:
            raise AssertionError(f"unexpected request {key}")
        answer = self.routes[key]
        if isinstance(answer, BaseException):
            raise answer
        if isinstance(answer, bytes):
            return answer
        return (FIXTURES / answer).read_bytes()


def run_main(lock, http, *extra):
    out = io.StringIO()
    code = cc.main(["--lock", str(lock), *extra], http=http, out=out)
    return code, out.getvalue()


def by_cve(findings, library):
    """One finding per CVE; where a source has several records, its best ranked."""
    return {f.cve: f for f in sorted(findings, key=lambda f: f.rank) if f.library == library}


class LockTests(unittest.TestCase):
    def test_parse_lock(self):
        self.assertEqual([(d.name, d.version) for d in CURRENT],
                         [("curl", "8.23.0"), ("openssl", "4.1.1"), ("nghttp2", "1.71.0"),
                          ("ngtcp2", "1.26.0"), ("nghttp3", "1.19.0")])
        self.assertEqual(CURRENT[0].commit, "3163ec065643ba20709f190111f42c3e1fe95273")
        self.assertEqual(CURRENT[0].tag, "curl-8_23_0")

    def test_parse_lock_rejects_garbage(self):
        with self.assertRaises(cc.SourceError):
            cc.parse_lock("curl curl-8_23_0\n")
        with self.assertRaises(cc.SourceError):
            cc.parse_lock("# only a comment\n")

    def test_version_order(self):
        k = cc.version_key
        self.assertLess(k("8.9.0"), k("8.10.0"))
        self.assertLess(k("1.1.1"), k("1.1.1a"))
        self.assertLess(k("1.1.1t"), k("1.1.1zg"))
        self.assertLess(k("3.0.8"), k("4.1.1"))
        self.assertEqual(k("curl-8_23_0"), k("8.23.0"))
        self.assertEqual(k("v1.71.0"), k("1.71.0"))

    def test_cvss3_score(self):
        self.assertEqual(cc.cvss3("CVSS:3.1/AV:N/AC:H/PR:N/UI:N/S:U/C:H/I:N/A:H"), "7.4 High")
        self.assertEqual(cc.cvss3("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:L"), "5.3 Medium")
        self.assertEqual(cc.cvss3("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H"), "10.0 Critical")
        self.assertIsNone(cc.cvss3("CVSS:4.0/AV:N/AC:L/AT:N/PR:N/UI:N/VC:H/VI:H/VA:H/SC:N/SI:N/SA:N"))


class VulnerableVersionTests(unittest.TestCase):
    def test_osv_flags_curl_8_11_0(self):
        found = by_cve(cc.check_osv(FakeHttp(), OLD[0]), "curl")
        f = found["CVE-2025-10148"]
        self.assertEqual(f.fixed, "8.16.0")
        self.assertEqual(f.severity, "Low")
        self.assertEqual(f.link, "https://curl.se/docs/CVE-2025-10148.html")
        self.assertGreater(len(found), 50)

    def test_curl_feed_flags_curl_8_11_0(self):
        found = by_cve(cc.check_curl_feed(FakeHttp(), OLD[0]), "curl")
        self.assertEqual(found["CVE-2025-10148"].fixed, "8.16.0")
        self.assertEqual(found["CVE-2025-10148"].severity, "Low")

    def test_osv_and_curl_feed_agree(self):
        http = FakeHttp()
        osv = set(by_cve(cc.check_osv(http, OLD[0]), "curl"))
        feed = set(by_cve(cc.check_curl_feed(http, OLD[0]), "curl"))
        self.assertEqual(osv, feed)

    def test_osv_flags_openssl_3_0_0(self):
        f = by_cve(cc.check_osv(FakeHttp(), OLD[1]), "openssl")["CVE-2023-0286"]
        self.assertEqual(f.fixed, "3.0.8")
        self.assertEqual(f.severity, "7.4 High")

    def test_openssl_feed_flags_openssl_3_0_0(self):
        found = by_cve(cc.check_openssl_feed(FakeHttp(), OLD[1]), "openssl")
        self.assertEqual(found["CVE-2023-0286"].fixed, "3.0.8")
        self.assertEqual(found["CVE-2023-0286"].severity, "High")
        self.assertEqual(found["CVE-2023-0286"].link,
                         "https://openssl-library.org/news/vulnerabilities/#CVE-2023-0286")
        self.assertIn("CVE-2022-3996", found)  # a lessThanOrEqual range
        self.assertNotIn("CVE-2026-95691", found)  # 4.x only
        self.assertNotIn("CVE-2016-2183", found)  # 'unaffected' entry only

    def test_openssl_feed_fix_boundary(self):
        dep = cc.Dep("openssl", "openssl-4.1.0", "0" * 40, "4.1.0")
        found = by_cve(cc.check_openssl_feed(FakeHttp(), dep), "openssl")
        self.assertEqual(found["CVE-2026-95691"].fixed, "4.1.1")
        self.assertEqual(found["CVE-2026-95691"].severity, "Low")

    def test_openssl_feed_reads_records_with_the_new_product_name(self):
        index = {("GET", cc.OPENSSL_INDEX, None): b'<a href="cve-2026-72896.json">'}
        found = by_cve(cc.check_openssl_feed(FakeHttp(index), CURRENT[1]), "openssl")
        self.assertEqual(found["CVE-2026-72896"].fixed, "4.1.2")
        self.assertEqual(found["CVE-2026-72896"].severity, "Low")

    def test_osv_flags_nghttp2_1_50_0(self):
        found = by_cve(cc.check_osv(FakeHttp(), OLD[2]), "nghttp2")
        self.assertEqual(found["CVE-2024-28182"].fixed, "1.61.0")
        self.assertIn("CVE-2023-44487", found)

    def test_github_advisories_flag_nghttp2_1_50_0(self):
        found = by_cve(cc.check_nghttp2_advisories(FakeHttp(), OLD[2]), "nghttp2")
        self.assertEqual(found["CVE-2024-28182"].fixed, "1.61.0")
        self.assertEqual(found["CVE-2024-28182"].severity, "Medium")
        self.assertEqual(found["CVE-2026-27135"].fixed, "1.68.1")  # a "<=" range

    def test_osv_flags_ngtcp2_1_9_0(self):
        found = by_cve(cc.check_osv(FakeHttp(), OLD[3]), "ngtcp2")
        self.assertIn("CVE-2024-52811", found)  # a range of the one version "= 1.9.0"
        self.assertEqual(found["CVE-2026-40170"].fixed, "1.22.1")

    def test_github_advisories_flag_ngtcp2_1_9_0(self):
        found = by_cve(cc.check_ngtcp2_advisories(FakeHttp(), OLD[3]), "ngtcp2")
        self.assertEqual(found["CVE-2024-52811"].fixed, "1.9.1")  # range "v1.9.0": that version only
        self.assertEqual(found["CVE-2024-52811"].severity, "High")
        self.assertEqual(found["CVE-2026-40170"].fixed, "1.22.1")
        later = cc.Dep("ngtcp2", "v1.10.0", "0" * 40, "1.10.0")
        self.assertNotIn("CVE-2024-52811", by_cve(cc.check_ngtcp2_advisories(FakeHttp(), later), "ngtcp2"))

    def test_nghttp3_without_advisories_is_clean(self):
        self.assertEqual(cc.check_nghttp3_advisories(FakeHttp(), CURRENT[4]), [])

    def test_old_lock_fails_and_merges_sources(self):
        with tempfile.TemporaryDirectory() as tmp:
            issues = pathlib.Path(tmp) / "issues.json"
            code, out = run_main(FIXTURES / "deps-old.lock", FakeHttp(), "--issues", str(issues))
            self.assertEqual(code, 1)
            self.assertRegex(out, r"curl\s+8\.11\.0\s+CVE-2025-10148\s+Low\s+8\.16\.0\s+https://curl\.se/docs/CVE-2025-10148\.html")
            self.assertEqual(len(re.findall(r"^curl\s+\S+\s+CVE-2025-10148\s", out, re.M)), 1)  # merged, one row
            data = json.loads(issues.read_text())
            titles = [i["title"] for i in data]
            self.assertIn("CVE-2025-10148 in curl 8.11.0", titles)
            self.assertIn("CVE-2023-0286 in openssl 3.0.0", titles)
            self.assertIn("CVE-2024-52811 in ngtcp2 1.9.0", titles)
            self.assertEqual(len(titles), len(set(titles)))
            body = next(i["body"] for i in data if i["title"] == "CVE-2025-10148 in curl 8.11.0")
            self.assertIn("8.16.0", body)
            self.assertIn("b1ef0e1a01c0bb6ee5367bd9c186a603bde3615a", body)
            self.assertIn("OSV", body)
            self.assertIn("curl.se", body)


class CurrentVersionTests(unittest.TestCase):
    def test_current_lock_is_clean(self):
        with tempfile.TemporaryDirectory() as tmp:
            issues = pathlib.Path(tmp) / "issues.json"
            code, out = run_main(FIXTURES / "deps-current.lock", FakeHttp(), "--issues", str(issues))
            self.assertEqual(code, 0, out)
            self.assertIn("No known CVEs", out)
            self.assertEqual(json.loads(issues.read_text()), [])

    def test_every_source_was_asked(self):
        http = FakeHttp()
        run_main(FIXTURES / "deps-current.lock", http)
        urls = {c[1] for c in http.calls}
        for url in (cc.OSV_QUERY, cc.CURL_FEED, cc.OPENSSL_INDEX, cc.NGHTTP2_ADVISORIES,
                    cc.NGTCP2_ADVISORIES, cc.NGHTTP3_ADVISORIES, cc.OPENSSL_INDEX + "cve-2023-0286.json"):
            self.assertIn(url, urls)


class ReviewedTests(unittest.TestCase):
    """cve-reviewed.txt, on the old pins, which have many findings."""

    def run_reviewed(self, text, overrides=None):
        with tempfile.TemporaryDirectory() as tmp:
            reviewed, issues = pathlib.Path(tmp) / "reviewed.txt", pathlib.Path(tmp) / "issues.json"
            reviewed.write_text(text)
            code, out = run_main(FIXTURES / "deps-old.lock", FakeHttp(overrides),
                                 "--reviewed", str(reviewed), "--issues", str(issues))
            return code, out, json.loads(issues.read_text()) if issues.exists() else None

    def all_entries(self):
        findings, _ = cc.check(OLD, FakeHttp())
        return [f"{f.cve} {f.library} {f.version} not built" for f in findings]

    def test_only_reviewed_cves_pass_and_are_still_printed(self):
        entries = self.all_entries()
        code, out, issues = self.run_reviewed("# comment\n\n" + "\n".join(entries))
        self.assertEqual(code, 0, out)
        self.assertEqual(issues, [])
        self.assertIn("CVE-2024-28182 in nghttp2 1.50.0: not built", out)

    def test_one_cve_that_is_not_reviewed_fails(self):
        entries = [e for e in self.all_entries() if "CVE-2024-28182" not in e]
        code, out, issues = self.run_reviewed("\n".join(entries))
        self.assertEqual(code, 1, out)
        self.assertEqual([i["title"] for i in issues], ["CVE-2024-28182 in nghttp2 1.50.0"])

    def test_entry_for_another_version_does_not_count(self):
        entries = [e.replace("nghttp2 1.50.0", "nghttp2 1.49.0") for e in self.all_entries()]
        code, out, _ = self.run_reviewed("\n".join(entries))
        self.assertEqual(code, 1, out)

    def test_failed_source_still_fails(self):
        overrides = {("GET", cc.CURL_FEED, None): cc.SourceError("down")}
        code, out, _ = self.run_reviewed("\n".join(self.all_entries()), overrides)
        self.assertEqual(code, 2, out)

    def test_entry_without_a_reason_is_an_error(self):
        code, out, _ = self.run_reviewed("CVE-2024-28182 nghttp2 1.50.0")
        self.assertEqual(code, 2, out)

    def test_the_real_file_parses(self):
        cc.parse_reviewed((HERE.parent.parent / "cve-reviewed.txt").read_text())


class ErrorTests(unittest.TestCase):
    """A source that cannot be read must never look like a clean result."""

    def assert_fails_loudly(self, overrides, needle):
        code, out = run_main(FIXTURES / "deps-current.lock", FakeHttp(overrides))
        self.assertEqual(code, 2, out)
        self.assertNotIn("No known CVEs", out)
        self.assertIn("ERROR", out)
        self.assertIn(needle, out)

    def osv_key(self, sha):
        return ("POST", cc.OSV_QUERY, json.dumps({"commit": sha}, sort_keys=True))

    def test_osv_http_error(self):
        self.assert_fails_loudly({self.osv_key(CURRENT[0].commit): cc.SourceError("HTTP 503 from api.osv.dev")}, "HTTP 503")

    def test_osv_invalid_json(self):
        self.assert_fails_loudly({self.osv_key(CURRENT[1].commit): b"<html>oops</html>"}, "not JSON")

    def test_osv_unexpected_shape(self):
        self.assert_fails_loudly({self.osv_key(CURRENT[2].commit): b'{"vulns": "nope"}'}, "unexpected")

    def test_osv_canary_empty(self):
        # OSV answering "nothing" for a commit we know is vulnerable means its index is broken
        self.assert_fails_loudly({self.osv_key(cc.CANARIES["openssl"]): b"{}"}, "canary")

    def test_curl_feed_down(self):
        self.assert_fails_loudly({("GET", cc.CURL_FEED, None): cc.SourceError("timed out")}, "timed out")

    def test_curl_feed_empty(self):
        self.assert_fails_loudly({("GET", cc.CURL_FEED, None): b"[]"}, "unexpected")

    def test_openssl_index_without_links(self):
        self.assert_fails_loudly({("GET", cc.OPENSSL_INDEX, None): b"<html></html>"}, "no CVE files")

    def test_openssl_unknown_product(self):
        record = json.loads((FIXTURES / "openssl/cve-2023-0286.json").read_text())
        record["containers"]["cna"]["affected"][0]["product"] = "OpenSSL Toolkit"
        self.assert_fails_loudly({("GET", cc.OPENSSL_INDEX + "cve-2023-0286.json", None): json.dumps(record).encode()},
                                 "OpenSSL Toolkit")

    def test_openssl_record_missing(self):
        self.assert_fails_loudly({("GET", cc.OPENSSL_INDEX + "cve-2023-0286.json", None): cc.SourceError("HTTP 404")}, "HTTP 404")

    def test_github_advisories_wrong_shape(self):
        self.assert_fails_loudly({("GET", cc.NGHTTP2_ADVISORIES, None): b'{"message": "API rate limit exceeded"}'}, "rate limit")

    def test_github_advisories_wrong_shape_where_empty_is_fine(self):
        self.assert_fails_loudly({("GET", cc.NGHTTP3_ADVISORIES, None): b'{"message": "API rate limit exceeded"}'}, "rate limit")

    def test_github_advisories_empty_where_some_are_known(self):
        self.assert_fails_loudly({("GET", cc.NGTCP2_ADVISORIES, None): b"[]"}, "unexpected")

    def test_ngtcp2_canary_empty(self):
        self.assert_fails_loudly({self.osv_key(cc.CANARIES["ngtcp2"]): b"{}"}, "canary")

    def test_findings_still_reported_with_errors(self):
        overrides = {("GET", cc.CURL_FEED, None): cc.SourceError("HTTP 500")}
        code, out = run_main(FIXTURES / "deps-old.lock", FakeHttp(overrides))
        self.assertEqual(code, 2)
        self.assertIn("CVE-2025-10148", out)
        self.assertIn("HTTP 500", out)

    def test_osv_pagination(self):
        sha = CURRENT[0].commit
        first = json.dumps({"vulns": [], "next_page_token": "abc"}).encode()
        overrides = {
            self.osv_key(sha): first,
            ("POST", cc.OSV_QUERY, json.dumps({"commit": sha, "page_token": "abc"}, sort_keys=True)):
                "osv/commit-b1ef0e1a01c0bb6ee5367bd9c186a603bde3615a.json",
        }
        found = by_cve(cc.check_osv(FakeHttp(overrides), CURRENT[0]), "curl")
        self.assertIn("CVE-2025-10148", found)


class RealHttpTests(unittest.TestCase):
    def test_unreachable_host_raises_source_error(self):
        http = cc.Http(timeout=2, retries=2, sleep=lambda s: None)
        with self.assertRaises(cc.SourceError):
            http.request("GET", "http://127.0.0.1:9/")


if __name__ == "__main__":
    unittest.main()

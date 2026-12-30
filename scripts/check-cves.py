#!/usr/bin/env python3
"""Checks the libraries pinned in deps.lock for known vulnerabilities (CVEs).

Sources, merged by CVE id:
  OSV (https://osv.dev)  every library, queried by the pinned commit. Before
                         trusting an empty answer, a known-vulnerable commit
                         of the same library (CANARIES) must return advisories.
  curl                   https://curl.se/docs/vuln.json (curl's own OSV feed)
  OpenSSL                https://openssl-library.org/news/secjson/ (CVE JSON 5)
  nghttp2, ngtcp2,       their GitHub security advisories (nghttp3 has had none
  nghttp3                so far, so an empty list is fine for it)

usage: check-cves.py [--lock deps.lock] [--reviewed cve-reviewed.txt] [--issues issues.json]

CVEs listed in cve-reviewed.txt for the exact pinned version do not affect
Gabriel: they are printed, but do not fail the check and get no issue.

Exit status: 0 no known CVEs (or only reviewed ones), 1 CVEs found, 2 a source could not be read
(the result is unknown; found CVEs are still printed). --issues writes one
{"title", "body"} per CVE for the workflow that files GitHub issues.
Python 3.9+, standard library only. Tests: python3 -m unittest discover -s scripts/tests
"""
import argparse
import concurrent.futures
import json
import math
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.request

OSV_QUERY = "https://api.osv.dev/v1/query"
CURL_FEED = "https://curl.se/docs/vuln.json"
OPENSSL_INDEX = "https://openssl-library.org/news/secjson/"
OPENSSL_PRODUCTS = ("OpenSSL", "OpenSSL Library")  # renamed in December 2026
NGHTTP2_ADVISORIES = "https://api.github.com/repos/nghttp2/nghttp2/security-advisories?per_page=100"
NGTCP2_ADVISORIES = "https://api.github.com/repos/ngtcp2/ngtcp2/security-advisories?per_page=100"
NGHTTP3_ADVISORIES = "https://api.github.com/repos/ngtcp2/nghttp3/security-advisories?per_page=100"

# Release commits with known CVEs: curl-8_11_0, openssl-3.0.0, nghttp2 v1.50.0,
# ngtcp2 v1.9.0. nghttp3 has no known CVE, so no canary.
CANARIES = {
    "curl": "b1ef0e1a01c0bb6ee5367bd9c186a603bde3615a",
    "openssl": "89cd17a031e022211684eb7eb41190cf1910f9fa",
    "nghttp2": "87fef4ab71bebb2168f8d3d554df8d2f0f01f497",
    "ngtcp2": "491193ce1fcff6dcaf2518cf054298700e077112",
}


class SourceError(Exception):
    """A source could not be read or answered something unexpected."""


class Dep:
    def __init__(self, name, tag, commit, version):
        self.name, self.tag, self.commit, self.version = name, tag, commit, version


class Finding:
    """rank: 2 the project's own feed, 1 its record on OSV (CURL-CVE-*, GHSA-*),
    0 a generic CVE-* record on OSV. Merged fields come from the highest rank."""

    def __init__(self, dep, cve, source, rank, severity=None, fixed=None, link=None, summary=None):
        self.library, self.version, self.tag, self.commit = dep.name, dep.version, dep.tag, dep.commit
        self.cve, self.severity, self.fixed, self.link, self.summary = cve, severity, fixed, link, summary
        self.sources, self.rank = [source], rank


# deps.lock and versions

def parse_lock(text):
    deps = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) != 3 or not re.fullmatch(r"[0-9a-f]{40}", parts[2]):
            raise SourceError(f"deps.lock: cannot parse line {line!r}")
        deps.append(Dep(parts[0], parts[1], parts[2], version_of(parts[1])))
    if not deps:
        raise SourceError("deps.lock lists no libraries")
    return deps


def parse_reviewed(text):
    """{(cve, library, version): reason}; a reason is required."""
    reviewed = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 3)
        if len(parts) != 4:
            raise SourceError(f"cve-reviewed.txt: cannot parse line {line!r}")
        reviewed[tuple(parts[:3])] = parts[3]
    return reviewed


def version_of(tag):
    """curl-8_23_0, openssl-4.1.1, v1.71.0, v1.26.0 -> 8.23.0, 4.1.1, 1.71.0, 1.26.0"""
    return re.sub(r"^(curl-|openssl-|nghttp2-|v)", "", tag.lower()).replace("_", ".")


def version_key(version):
    """Orders 8.9.0 < 8.10.0 and OpenSSL's 1.1.1 < 1.1.1a < 1.1.1zg."""
    tokens = re.findall(r"\d+|[a-z]+", version_of(str(version)))
    return tuple((0, int(t)) if t.isdigit() else (1, t) for t in tokens)


def in_range(version, low, high, high_inclusive=False):
    v = version_key(version)
    if low not in (None, "0") and v < version_key(low):
        return False
    if high is None:
        return True
    return v <= version_key(high) if high_inclusive else v < version_key(high)


# HTTP

class Http:
    def __init__(self, timeout=30, retries=3, sleep=time.sleep, github_token=None):
        self.timeout, self.retries, self.sleep = timeout, retries, sleep
        self.github_token = github_token

    def request(self, method, url, body=None):
        headers = {"User-Agent": "gabriel-check-cves"}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if url.startswith("https://api.github.com/"):
            headers["Accept"] = "application/vnd.github+json"
            if self.github_token:
                headers["Authorization"] = f"Bearer {self.github_token}"
        for attempt in range(1, self.retries + 1):
            try:
                req = urllib.request.Request(url, data=data, headers=headers, method=method)
                with urllib.request.urlopen(req, timeout=self.timeout) as response:
                    return response.read()
            except urllib.error.HTTPError as e:
                error = f"HTTP {e.code} from {url}"
                if e.code < 500 and e.code != 429:
                    raise SourceError(error) from None
            except (urllib.error.URLError, OSError) as e:
                error = f"{url}: {getattr(e, 'reason', e)}"
            if attempt < self.retries:
                self.sleep(2 ** attempt)
        raise SourceError(f"{error} (after {self.retries} attempts)")


def get_json(http, method, url, body=None):
    raw = http.request(method, url, body)
    try:
        return json.loads(raw)
    except ValueError:
        raise SourceError(f"{url} answered with something that is not JSON: {raw[:80]!r}") from None


def unexpected(source, detail):
    return SourceError(f"{source}: unexpected answer ({detail}); the format may have changed")


# OSV records (used for OSV itself and for curl's feed, which is OSV too)

def cve_id(record):
    for name in [record.get("id", "")] + list(record.get("aliases") or []):
        if name.startswith("CVE-"):
            return name
    return record.get("id")


def osv_intervals(record):
    """(introduced, fixed_or_last_affected, last_affected?) for every version range."""
    out = []
    for affected in record.get("affected") or []:
        for r in affected.get("ranges") or []:
            event_lists = []
            if r.get("type") in ("SEMVER", "ECOSYSTEM"):
                event_lists.append(r.get("events") or [])
            for extracted in (r.get("database_specific") or {}).get("extracted_events") or []:
                event_lists.append(extracted.get("range") or [])
            for events in event_lists:
                start = None
                for e in events:
                    if "introduced" in e:
                        start = e["introduced"]
                    elif "fixed" in e or "last_affected" in e:
                        last = "last_affected" in e
                        out.append((start or "0", e["last_affected" if last else "fixed"], last))
                        start = None
                if start is not None:
                    out.append((start, None, False))
    def is_version(x):  # extracted events can hold commits or nested objects
        return x is None or isinstance(x, bool) or (isinstance(x, str) and not re.fullmatch(r"[0-9a-f]{40}", x))
    return [i for i in out if all(map(is_version, i))]


def osv_fixed(record, version):
    """The release that fixes `version`, from the record's version ranges. curl's
    records (the ones with last_affected) also list fixes in backport releases
    that are not public tags, such as 8.14.2: for them take the highest fix,
    which is the mainline release."""
    intervals = osv_intervals(record)
    if (record.get("database_specific") or {}).get("last_affected"):
        fixes = [high for _, high, last in intervals if high and not last]
        best = max(fixes, key=version_key) if fixes else None
        return best if best and version_key(best) > version_key(version) else None
    for low, high, last in intervals:
        if in_range(version, low, high, last):
            return None if last else high
    later = [high for _, high, last in intervals if high and not last and version_key(high) > version_key(version)]
    return min(later, key=version_key) if later else None


def osv_affects(record, version):
    for affected in record.get("affected") or []:
        if version in (affected.get("versions") or []):
            return True
    return any(in_range(version, low, high, last) for low, high, last in osv_intervals(record))


def osv_severity(record):
    text = (record.get("database_specific") or {}).get("severity")
    if text:
        return str(text).capitalize()
    for s in record.get("severity") or []:
        if s.get("type") == "CVSS_V3":
            score = cvss3(s.get("score", ""))
            if score:
                return score
    return None


def osv_link(record, cve):
    www = (record.get("database_specific") or {}).get("www")
    return www or f"https://osv.dev/vulnerability/{record.get('id', cve)}"


CVSS3 = {
    "AV": {"N": 0.85, "A": 0.62, "L": 0.55, "P": 0.2},
    "AC": {"L": 0.77, "H": 0.44},
    "UI": {"N": 0.85, "R": 0.62},
    "CIA": {"H": 0.56, "L": 0.22, "N": 0.0},
}


def cvss3(vector):
    """CVSS 3.x base score and rating, e.g. "7.4 High"; None for other vectors."""
    if not vector.startswith("CVSS:3."):
        return None
    m = dict(p.split(":", 1) for p in vector.split("/")[1:] if ":" in p)
    try:
        changed = m["S"] == "C"
        pr = {"N": 0.85, "L": 0.68 if changed else 0.62, "H": 0.5 if changed else 0.27}[m["PR"]]
        c, i, a = (CVSS3["CIA"][m[k]] for k in ("C", "I", "A"))
        iss = 1 - (1 - c) * (1 - i) * (1 - a)
        impact = 7.52 * (iss - 0.029) - 3.25 * (iss - 0.02) ** 15 if changed else 6.42 * iss
        exploit = 8.22 * CVSS3["AV"][m["AV"]] * CVSS3["AC"][m["AC"]] * pr * CVSS3["UI"][m["UI"]]
    except KeyError:
        return None
    if impact <= 0:
        score = 0.0
    else:
        total = min((1.08 if changed else 1) * (impact + exploit), 10)
        n = round(total * 100000)  # CVSS 3.1 "Roundup"
        score = n / 100000 if n % 10000 == 0 else (math.floor(n / 10000) + 1) / 10
    rating = "None" if score == 0 else "Low" if score < 4 else "Medium" if score < 7 else "High" if score < 9 else "Critical"
    return f"{score:.1f} {rating}"


# sources

def osv_query_commit(http, commit):
    vulns, body = [], {"commit": commit}
    while True:
        answer = get_json(http, "POST", OSV_QUERY, body)
        if not isinstance(answer, dict) or not isinstance(answer.get("vulns", []), list):
            raise unexpected("OSV", f"for commit {commit}: {str(answer)[:80]}")
        vulns += answer.get("vulns", [])
        if not answer.get("next_page_token"):
            return vulns
        body = {"commit": commit, "page_token": answer["next_page_token"]}


def check_osv(http, dep):
    canary = CANARIES.get(dep.name)
    if canary and canary != dep.commit and not osv_query_commit(http, canary):
        raise SourceError(f"OSV returned no advisories for the {dep.name} canary commit {canary}, "
                          "which has known CVEs: OSV's commit index looks broken, so an empty answer means nothing")
    findings = []
    for record in osv_query_commit(http, dep.commit):
        if record.get("withdrawn"):
            continue
        cve = cve_id(record)
        rank = 0 if record.get("id", "").startswith("CVE-") else 1
        findings.append(Finding(dep, cve, "OSV " + record.get("id", cve), rank, osv_severity(record),
                                osv_fixed(record, dep.version), osv_link(record, cve), record.get("summary")))
    if canary == dep.commit and not findings:
        raise SourceError(f"OSV returned no advisories for the {dep.name} canary commit {canary}")
    return findings


def check_curl_feed(http, dep):
    records = get_json(http, "GET", CURL_FEED)
    if not isinstance(records, list) or not records:
        raise unexpected("curl vuln.json", "not a non-empty list")
    findings = []
    for record in records:
        if not isinstance(record, dict):
            raise unexpected("curl vuln.json", "an entry is not an object")
        if osv_affects(record, dep.version):
            cve = cve_id(record)
            findings.append(Finding(dep, cve, "curl vuln.json", 2, osv_severity(record), osv_fixed(record, dep.version),
                                    osv_link(record, cve), record.get("summary")))
    return findings


def check_openssl_feed(http, dep):
    index = http.request("GET", OPENSSL_INDEX).decode("utf-8", "replace")
    names = sorted(set(re.findall(r'href="(cve-\d{4}-\d+\.json)"', index)))
    if not names:
        raise SourceError(f"{OPENSSL_INDEX} lists no CVE files; the page may have changed")
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        records = list(pool.map(lambda n: get_json(http, "GET", OPENSSL_INDEX + n), names))
    findings = []
    for name, record in zip(names, records):
        try:
            cve = record["cveMetadata"]["cveId"]
            cna = record["containers"]["cna"]
        except (KeyError, TypeError):
            raise unexpected("OpenSSL " + name, "no cveMetadata.cveId or containers.cna") from None
        severity = next((m["other"]["content"].get("text") for m in cna.get("metrics") or []
                         if isinstance((m.get("other") or {}).get("content"), dict)), None)
        for affected in cna.get("affected") or []:
            if affected.get("product") not in OPENSSL_PRODUCTS:  # skipping it could hide a CVE
                raise unexpected("OpenSSL " + name, f"product {affected.get('product')!r}")
            for v in affected.get("versions") or []:
                if v.get("status") != "affected":
                    continue
                if "lessThan" in v:
                    hit, fixed = in_range(dep.version, v["version"], v["lessThan"]), v["lessThan"]
                elif "lessThanOrEqual" in v:
                    hit, fixed = in_range(dep.version, v["version"], v["lessThanOrEqual"], True), None
                else:
                    hit, fixed = version_key(dep.version) == version_key(v.get("version", "")), None
                if hit:
                    findings.append(Finding(dep, cve, "OpenSSL secjson", 2, severity, fixed,
                                            f"https://openssl-library.org/news/vulnerabilities/#{cve}", cna.get("title")))
    return findings


def ghsa_range_hit(version, spec):
    """GitHub's vulnerable_version_range, e.g. "< 1.61.0" or ">= 1.2.0, < 1.3.0"."""
    for part in spec.split(","):
        m = re.fullmatch(r"\s*(<=|>=|<|>|=)?\s*(\S+)\s*", part)
        if not m:
            raise unexpected("GitHub advisories", f"version range {spec!r}")
        op, bound = m.group(1) or "=", version_key(m.group(2))
        v = version_key(version)
        if not {"<": v < bound, "<=": v <= bound, ">": v > bound, ">=": v >= bound, "=": v == bound}[op]:
            return False
    return True


def check_github_advisories(http, dep, url, may_be_empty=False):
    advisories = get_json(http, "GET", url)
    if not isinstance(advisories, list) or (not advisories and not may_be_empty):
        raise unexpected(f"GitHub advisories for {dep.name}", str(advisories)[:120])
    findings = []
    for a in advisories:
        if a.get("withdrawn_at") or a.get("state", "published") != "published":
            continue
        for v in a.get("vulnerabilities") or []:
            if v.get("vulnerable_version_range") and ghsa_range_hit(dep.version, v["vulnerable_version_range"]):
                findings.append(Finding(dep, a.get("cve_id") or a.get("ghsa_id"), "GitHub " + a.get("ghsa_id", "advisory"), 2,
                                        (a.get("severity") or "").capitalize() or None,
                                        v.get("patched_versions") or None, a.get("html_url"), a.get("summary")))
                break
    return findings


def check_nghttp2_advisories(http, dep):
    return check_github_advisories(http, dep, NGHTTP2_ADVISORIES)


def check_ngtcp2_advisories(http, dep):
    return check_github_advisories(http, dep, NGTCP2_ADVISORIES)


def check_nghttp3_advisories(http, dep):
    return check_github_advisories(http, dep, NGHTTP3_ADVISORIES, may_be_empty=True)


SOURCES = {
    "curl": [check_osv, check_curl_feed],
    "openssl": [check_osv, check_openssl_feed],
    "nghttp2": [check_osv, check_nghttp2_advisories],
    "ngtcp2": [check_osv, check_ngtcp2_advisories],
    "nghttp3": [check_osv, check_nghttp3_advisories],
}


def check(deps, http):
    """All findings merged by (library, CVE), and the errors of sources that failed."""
    groups, errors = {}, []
    for dep in deps:
        for source in SOURCES.get(dep.name, [check_osv]):
            try:
                found = source(http, dep)
            except SourceError as e:
                errors.append(f"{dep.name} {dep.version}, {source.__name__}: {e}")
                continue
            for f in found:
                groups.setdefault((f.library, f.cve), []).append(f)
    findings = []
    for key in sorted(groups, key=lambda k: (k[0], version_key(k[1]))):
        group = sorted(groups[key], key=lambda f: -f.rank)
        m = group[0]
        for field in ("severity", "fixed", "link", "summary"):
            setattr(m, field, next((getattr(f, field) for f in group if getattr(f, field)), None))
        m.sources = list(dict.fromkeys(s for f in group for s in f.sources))
        findings.append(m)
    return findings, errors


# output

def table(findings):
    rows = [("library", "version", "CVE", "severity", "fixed in", "link")]
    rows += [(f.library, f.version, f.cve, f.severity or "?", f.fixed or "?", f.link or "") for f in findings]
    widths = [max(len(r[i]) for r in rows) for i in range(5)]
    return "\n".join("  ".join(c.ljust(w) for c, w in zip(r, widths)) + "  " + r[5] for r in rows)


def issue_title(f):
    return f"{f.cve} in {f.library} {f.version}"


def issue_body(f):
    fix = (f"Update {f.library} to {f.fixed} or later" if f.fixed
           else f"Update {f.library} to a release that fixes {f.cve} (the fixed version is not known yet)")
    return "\n".join([
        f"The daily CVE check found **{f.cve}** in the pinned **{f.library} {f.version}**.",
        "",
        "| | |",
        "|---|---|",
        f"| Library | {f.library} `{f.tag}` (`{f.commit}`) |",
        f"| Summary | {f.summary or '?'} |",
        f"| Severity | {f.severity or '?'} |",
        f"| Fixed in | {f.fixed or '?'} |",
        f"| Details | {f.link or '?'} |",
        f"| Reported by | {', '.join(f.sources)} |",
        "",
        f"**Fix:** {fix}: `scripts/update-deps.sh` (or `{f.library.upper()}_TAG=<tag> scripts/update-deps.sh`), "
        "then `scripts/build-deps.sh`, run the tests and commit `Vendor/` and `deps.lock`.",
        "",
        "Opened by `.github/workflows/cve.yml` (`scripts/check-cves.py`). If Gabriel is not affected "
        "(for example the vulnerable feature is not built), add the CVE to `cve-reviewed.txt` with the reason and close "
        "this issue; until then the check keeps failing.",
    ])


def main(argv=None, http=None, out=sys.stdout):
    root = pathlib.Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--lock", default=str(root / "deps.lock"), help="deps.lock to check")
    parser.add_argument("--reviewed", default=str(root / "cve-reviewed.txt"), help="CVEs that do not affect Gabriel")
    parser.add_argument("--issues", help="write a JSON list of {title, body}, one per CVE that is not reviewed")
    args = parser.parse_args(argv)
    http = http or Http(github_token=os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN"))

    try:
        deps = parse_lock(pathlib.Path(args.lock).read_text())
        reviewed = parse_reviewed(pathlib.Path(args.reviewed).read_text())
    except (OSError, SourceError) as e:
        print(f"ERROR: {e}", file=out)
        return 2
    found, errors = check(deps, http)
    findings = [f for f in found if (f.cve, f.library, f.version) not in reviewed]
    harmless = [f for f in found if (f.cve, f.library, f.version) in reviewed]

    print("Checked: " + ", ".join(f"{d.name} {d.version} ({d.commit[:7]})" for d in deps), file=out)
    if findings:
        print(f"\n{len(findings)} known CVE(s):\n\n{table(findings)}", file=out)
    if harmless:
        print(f"\n{len(harmless)} reviewed CVE(s) that do not affect Gabriel (cve-reviewed.txt):\n", file=out)
        for f in harmless:
            print(f"  {f.cve} in {f.library} {f.version}: {reviewed[f.cve, f.library, f.version]}", file=out)
    if args.issues:
        issues = [{"title": issue_title(f), "body": issue_body(f)} for f in findings]
        pathlib.Path(args.issues).write_text(json.dumps(issues, indent=2) + "\n")
    if errors:
        print("\nERROR: these sources could not be checked, so the result is incomplete:", file=out)
        for e in errors:
            print(f"  - {e}", file=out)
        return 2
    if findings:
        return 1
    print("\nNo CVEs that affect Gabriel." if harmless else "No known CVEs.", file=out)
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""Writes the documentation for AI agents (https://llmstxt.org), from the same
sources as the DocC site, which agents cannot read because it renders with
JavaScript:

  llms.txt        index: what Gabriel is, how to add it, links to every guide
  llms-full.txt   every guide, the whole Swift reference and the C header, in one file
  llms/<name>.md  each guide as plain Markdown

usage: llms.py <docc catalog> <symbol graph dir> <C header> <output dir> <site url>
"""
import json
import pathlib
import re
import sys

catalog, graphs, header, out, site = sys.argv[1:6]
catalog, graphs, header, out = map(pathlib.Path, (catalog, graphs, header, out))
REPO = "https://github.com/sjapi/Gabriel"

# guides in reading order, as in the landing page's topic groups
landing = (catalog / "GabrielNet.md").read_text()
order = re.findall(r"<doc:(\w+)>", landing)


def plain(markdown):
    """DocC markdown to ordinary markdown: symbol and article links become text."""
    markdown = re.sub(r"(?<!`)``([^`\n]+)``(?!`)", lambda m: "`" + m[1].replace("/", ".") + "`", markdown)
    return re.sub(r"<doc:(\w+)>", lambda m: f"[{title(m[1])}]({site}/llms/{m[1]}.md)", markdown)


def title(name):
    return (catalog / f"{name}.md").read_text().splitlines()[0].lstrip("# ").strip()


def abstract(name):
    """The paragraph under the title, which DocC shows as the summary."""
    lines = (catalog / f"{name}.md").read_text().split("\n\n")
    return plain(lines[1].strip().replace("\n", " "))


def landing_text():
    """The landing page without its Topics section: links to guides are listed separately."""
    body = plain(landing.split("## Topics")[0]).strip()
    return re.sub(r"^# ``?GabrielNet``?", "# GabrielNet", body)


def swift_reference():
    symbols = []
    for path in sorted(graphs.glob("GabrielNet*.symbols.json")):
        for s in json.loads(path.read_text())["symbols"]:
            if "location" in s and s.get("docComment"):
                symbols.append(s)
    symbols.sort(key=lambda s: (s["pathComponents"], s["identifier"]["precise"]))
    parts = []
    for s in symbols:
        depth = min(len(s["pathComponents"]), 3)
        name = ".".join(s["pathComponents"])
        declaration = "".join(f["spelling"] for f in s["declarationFragments"])
        doc = "\n".join(line["text"] for line in s["docComment"]["lines"]).strip()
        parts.append(f"{'#' * (depth + 2)} {name}\n\n```swift\n{declaration}\n```\n\n{plain(doc)}\n")
    return "\n".join(parts)


(out / "llms").mkdir(parents=True, exist_ok=True)
for name in order:
    (out / "llms" / f"{name}.md").write_text(plain((catalog / f"{name}.md").read_text()).strip() + "\n")

intro = f"""# Gabriel

> HTTP client for iOS 17+ and macOS 14+: Swift async/await API (module `GabrielNet`, type `Gabriel`) over a C core built on libcurl and OpenSSL. One client per API, typed JSON with `Codable`, retries, bearer token refresh, downloads, stubs for tests.

Things agents get wrong:

- The module is `GabrielNet`: write `import GabrielNet`, not `import Gabriel`. The type is `Gabriel`.
- The SwiftPM product is `GabrielNet`: `.product(name: "GabrielNet", package: "Gabriel")`.
- curl and OpenSSL are built from source by `scripts/build-deps.sh` into `Artifacts/`; until they are built the package does not compile. Add it as a local package (`.package(path: "../Gabriel")`) after building.
- Errors are `Gabriel.Error` (`kind`, `status`, `response`, `decode(_:)`); a non-2xx status throws.
- Paths are relative to `baseURL`: `api.get("users/42")`, no leading slash needed.
- Tests: set `$0.transport` to a closure returning `Gabriel.Response`; no network, no URLProtocol.
"""

index = [intro, "## Guides\n"]
index += [f"- [{title(n)}]({site}/llms/{n}.md): {abstract(n)}" for n in order]
index += [
    "\n## Reference\n",
    f"- [Everything in one file]({site}/llms-full.txt): all guides, the full Swift API with doc comments, and the C header",
    f"- [C header]({REPO}/blob/main/Sources/CGabriel/include/gabriel.h): the C API, documented inline",
    "\n## Optional\n",
    f"- [Contributing with an agent]({REPO}/blob/main/AGENTS.md): build, test and repository rules",
    f"- [HTML documentation]({site}/documentation/gabrielnet/): the same content for people",
]
(out / "llms.txt").write_text("\n".join(index) + "\n")

full = [intro, landing_text()]
full += [plain((catalog / f"{n}.md").read_text()).strip() for n in order]
full += ["# Swift API reference\n\n" + swift_reference()]
full += ["# C API reference\n\n```c\n" + header.read_text().strip() + "\n```"]
(out / "llms-full.txt").write_text("\n\n---\n\n".join(full) + "\n")

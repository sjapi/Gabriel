#!/bin/sh
# Builds the documentation with the toolchain's own docc, no plugin needed:
# symbol graphs from SwiftPM (Swift API) and clang -extract-api (C API), then
# docc convert. Any warning (broken link, unknown symbol) fails the build.
# Also writes llms.txt and llms-full.txt for AI agents (scripts/llms.py).
#
#   scripts/docs.sh             writes .build/docs; open it with scripts/docs.sh --serve
#   scripts/docs.sh --serve     builds, then serves http://localhost:8000/Gabriel/
#   scripts/docs.sh --publish   builds, then commits the site to the gh-pages branch and pushes it
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
GRAPHS=$ROOT/.build/symbol-graphs
OUT=$ROOT/.build/docs
BASE=Gabriel
tool() { command -v "$1" 2>/dev/null || xcrun --find "$1"; }

rm -rf "$GRAPHS" "$OUT"
mkdir -p "$GRAPHS"
SWIFT_GRAPHS="$(swift build --show-bin-path)/../symbolgraph"
rm -rf "$SWIFT_GRAPHS"
# also tries the test bundle and fails on it; the library graphs are written anyway
swift package dump-symbol-graph --minimum-access-level public >/dev/null 2>&1 || true
cp "$SWIFT_GRAPHS"/GabrielNet*.symbols.json "$GRAPHS"/
"$(tool clang)" -extract-api --product-name=CGabriel -x c-header \
    "$ROOT/Sources/CGabriel/include/gabriel.h" -o "$GRAPHS/CGabriel.symbols.json"
# every public symbol written in the source needs a doc comment
python3 -I - "$GRAPHS" <<'EOF'
import json, pathlib, sys
missing = [".".join(s["pathComponents"]) for f in pathlib.Path(sys.argv[1]).glob("*.symbols.json")
           for s in json.loads(f.read_text())["symbols"] if "location" in s and not s.get("docComment")]
if missing:
    sys.exit("undocumented:\n  " + "\n  ".join(sorted(missing)))
EOF
"$(tool docc)" convert Sources/GabrielNet/Gabriel.docc \
    --additional-symbol-graph-dir "$GRAPHS" \
    --fallback-display-name GabrielNet --fallback-bundle-identifier io.github.sjapi.gabriel \
    --output-dir "$OUT" --transform-for-static-hosting --hosting-base-path "$BASE" \
    --source-service github --source-service-base-url https://github.com/sjapi/Gabriel/blob/main \
    --checkout-path "$ROOT" --warnings-as-errors
# the same content as plain Markdown for AI agents: llms.txt, llms-full.txt, llms/*.md
python3 -I "$ROOT/scripts/llms.py" Sources/GabrielNet/Gabriel.docc "$GRAPHS" \
    "$ROOT/Sources/CGabriel/include/gabriel.h" "$OUT" "https://sjapi.github.io/$BASE"
# the Gabriel knot instead of the default DocC icon
cp "$ROOT/docs/brand/favicon.ico" "$ROOT/docs/brand/favicon.svg" "$OUT/"
# the site root has no page of its own: send visitors to the module page
printf '<!DOCTYPE html><meta http-equiv="refresh" content="0; url=/%s/documentation/gabrielnet/">\n' "$BASE" > "$OUT/index.html"
echo "==> $OUT"

case "${1:-}" in
--serve)
    site=$(mktemp -d)
    ln -s "$OUT" "$site/$BASE"
    echo "==> http://localhost:8000/$BASE/"
    cd "$site" && python3 -m http.server 8000
    ;;
--publish)
    sha=$(git rev-parse --short HEAD)
    pages=$(mktemp -d)
    git worktree add --detach "$pages" >/dev/null
    trap 'git worktree remove --force "$pages"' EXIT
    cd "$pages"
    if git fetch -q origin gh-pages 2>/dev/null; then git checkout -q -B gh-pages FETCH_HEAD; else git checkout -q --orphan gh-pages; fi
    git rm -rfq --ignore-unmatch . && git clean -ffdxq
    cp -R "$OUT"/. .
    touch .nojekyll
    git add -A
    git commit -qm "Publish documentation for $sha"
    git push -q origin gh-pages
    echo "==> https://sjapi.github.io/$BASE/"
    ;;
esac

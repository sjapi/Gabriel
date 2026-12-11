#!/bin/sh
# Makes the bodies and a throwaway CA in <dir>, then runs Caddy (brew install caddy) in the foreground.
# usage: server/start.sh <dir>
# Simulator: xcrun simctl keychain booted add-root-cert <dir>/certs/ca.pem
# macOS: PERF_CA=<dir>/certs/ca.pem gabriel-perf local
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mkdir -p "${1:?usage: start.sh <dir>}" && cd "$1" && pwd)
[ -f "$dir/certs/ca.pem" ] || "$here/make-cert.sh" "$dir/certs" >/dev/null
mkdir -p "$dir/www"
printf '{"balance":"62235.38467666","confirmed":"62235.38467666","success":1,"unconfirmed":"0.00000000"}' > "$dir/www/small.json"
for n in 4 64; do
    [ -f "$dir/www/${n}m.bin" ] || head -c $((n * 1048576)) /dev/urandom > "$dir/www/${n}m.bin"
done
PERF_DIR=$dir exec caddy run --config "$here/Caddyfile" --adapter caddyfile

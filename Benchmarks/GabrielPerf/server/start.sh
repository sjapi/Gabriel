#!/bin/sh
# Makes the bodies and a throwaway CA in <dir>, then runs Caddy (brew install caddy) in the foreground.
# usage: server/start.sh <dir> [lan-ip]
# macOS:  PERF_CA=<dir>/certs/ca.pem gabriel-perf local
# With a LAN IP (a phone on the same Wi-Fi) the server listens on every interface and the
# certificate also names that IP; the script prints the TEST_RUNNER_ variables for xcodebuild.
# Phone (a package's tests need a host app there), from Benchmarks/GabrielPerf/Host:
#   export <the line this script prints>
#   TEST_RUNNER_PERF_PART=local xcodebuild test -project PerfHost.xcodeproj -scheme PerfHost \
#     -configuration Release -destination 'platform=iOS,name=<phone>' -allowProvisioningUpdates \
#     DEVELOPMENT_TEAM=<team> -only-testing:PerfHostTests/GabrielPerfTests/testPerf
# With another team, also pass PRODUCT_BUNDLE_IDENTIFIER=<your id>.
# For PERF_PART=remote, start a new shell: the test CA must not be set, or every real server fails.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mkdir -p "${1:?usage: start.sh <dir> [lan-ip]}" && cd "$1" && pwd)
ip=${2:-}
if [ ! -f "$dir/certs/ca.pem" ] || { [ -n "$ip" ] && ! grep -q "IP:$ip\$" "$dir/certs/leaf.ext"; }; then
    "$here/make-cert.sh" "$dir/certs" "$ip" >/dev/null
fi
mkdir -p "$dir/www"
printf '{"balance":"62235.38467666","confirmed":"62235.38467666","success":1,"unconfirmed":"0.00000000"}' > "$dir/www/small.json"
for n in 4 64; do
    [ -f "$dir/www/${n}m.bin" ] || head -c $((n * 1048576)) /dev/urandom > "$dir/www/${n}m.bin"
done
if [ -n "$ip" ]; then
    export PERF_BIND=0.0.0.0
    der=$(openssl x509 -in "$dir/certs/ca.pem" -outform der | base64 | tr -d '\n')
    echo "TEST_RUNNER_PERF_H1=http://$ip:8080 TEST_RUNNER_PERF_TLS=https://$ip:8443 TEST_RUNNER_PERF_CA_BASE64=$der"
fi
PERF_DIR=$dir exec caddy run --config "$here/Caddyfile" --adapter caddyfile

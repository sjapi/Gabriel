#!/bin/sh
# Makes a throwaway CA and a certificate for 127.0.0.1, localhost and an optional LAN IP.
# usage: make-cert.sh <dir> [lan-ip]
# iOS trusts a CA added this way only for leaf certificates with a SAN, serverAuth and
# at most 825 days of validity, so the leaf has all three.
set -eu
dir=${1:?usage: make-cert.sh <dir> [lan-ip]}
san="IP:127.0.0.1,DNS:localhost${2:+,IP:$2}"
# the CA may sign only for these names, so a leaked ca.key cannot impersonate any other site
names="permitted;IP:127.0.0.1/255.255.255.255,permitted;DNS:localhost${2:+,permitted;IP:$2/255.255.255.255}"
mkdir -p "$dir" && cd "$dir"
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 30 \
  -subj "/CN=Benchmark Local CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -addext "nameConstraints=critical,$names" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout key.pem -out leaf.csr -subj "/CN=127.0.0.1" 2>/dev/null
printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\n' "$san" > leaf.ext
openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out cert.pem -days 30 -sha256 -extfile leaf.ext 2>/dev/null
echo "$dir/ca.pem $dir/cert.pem $dir/key.pem"

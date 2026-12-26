#!/usr/bin/env bash
# Generates the throwaway test CA and server certificate for the TLS scenarios into image/tls/ (git-ignored).
# The certificate covers the chaos-beta release in namespace oxia-chaos (up to 6 servers) and localhost.
#   gen-tls.sh [days]   (default 30)
set -eu
D=$(cd "$(dirname "$0")" && pwd)/tls; DAYS=${1:-30}
mkdir -p "$D"
SAN="DNS:localhost,IP:127.0.0.1,DNS:*.chaos-beta-svc,DNS:*.chaos-beta-svc.oxia-chaos.svc.cluster.local,DNS:chaos-beta.oxia-chaos.svc.cluster.local,DNS:chaos-beta"
for i in 0 1 2 3 4 5; do SAN="$SAN,DNS:chaos-beta-$i.chaos-beta-svc,DNS:chaos-beta-$i.chaos-beta-svc.oxia-chaos.svc.cluster.local"; done
openssl req -x509 -newkey rsa:2048 -nodes -days "$DAYS" -subj /CN=oxia-chaos-ca -keyout "$D/ca.key" -out "$D/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=chaos-beta -keyout "$D/tls.key" -out "$D/tls.csr" 2>/dev/null
openssl x509 -req -in "$D/tls.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial -days "$DAYS" \
  -extfile <(printf "subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth" "$SAN") -out "$D/tls.crt" 2>/dev/null
rm -f "$D/tls.csr" "$D/ca.srl" "$D/ca.key"
echo "wrote $D/{ca.crt,tls.crt,tls.key}, valid $DAYS days"

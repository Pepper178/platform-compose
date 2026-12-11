#!/usr/bin/env bash
# make cert HOST=<name> CA_DIR=<dir>: issue the HTTPS server certificate for Traefik, signed by your own root CA.
# CA_DIR holds the CA certificate and key: <name>.crt + <name>.key (e.g. platform-infra bootstrap/ca/ with
# pepper-root-ca.crt/.key), or set CA_CRT and CA_KEY. Writes certs/tls.crt (server + CA) and certs/tls.key (0600).
# Re-run to renew (397 days). Clients must trust the root CA, the same import as for the cluster.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "make-cert: ERROR: $*" >&2; exit 1; }
HOST="${HOST:-}"
[[ "$HOST" =~ ^[A-Za-z0-9.-]+$ ]] || die "set HOST=<dns name>, e.g. make cert HOST=data-compose.example.com CA_DIR=<dir>"
if [[ -z "${CA_CRT:-}" || -z "${CA_KEY:-}" ]]; then
  [[ -n "${CA_DIR:-}" ]] || die "set CA_DIR=<dir with the CA .crt and .key> (or CA_CRT and CA_KEY)"
  mapfile -t keys < <(find "$CA_DIR" -maxdepth 1 -name '*.key')
  [[ ${#keys[@]} == 1 ]] || die "expected exactly one *.key in $CA_DIR, found ${#keys[@]}: set CA_CRT and CA_KEY"
  CA_KEY="${keys[0]}"; CA_CRT="${CA_KEY%.key}.crt"
fi
[[ -r "$CA_CRT" && -r "$CA_KEY" ]] || die "cannot read $CA_CRT / $CA_KEY"
command -v openssl >/dev/null || die "openssl not found"

out="$ROOT/certs"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
umask 077
openssl genrsa -out "$tmp/tls.key" 2048 2>/dev/null
openssl req -new -key "$tmp/tls.key" -subj "/CN=$HOST" -out "$tmp/tls.csr"
cat > "$tmp/ext.cnf" <<EXT
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:$HOST
EXT
openssl x509 -req -in "$tmp/tls.csr" -CA "$CA_CRT" -CAkey "$CA_KEY" -CAcreateserial -CAserial "$tmp/ca.srl" \
  -days 397 -sha256 -extfile "$tmp/ext.cnf" -out "$tmp/server.crt" 2>/dev/null
openssl verify -CAfile "$CA_CRT" "$tmp/server.crt" >/dev/null || die "issued certificate does not verify against $CA_CRT"
cat "$tmp/server.crt" "$CA_CRT" > "$out/tls.crt"
install -m 600 "$tmp/tls.key" "$out/tls.key"
chmod 644 "$out/tls.crt"
echo "make-cert: certs/tls.crt for $HOST ($(openssl x509 -in "$tmp/server.crt" -noout -enddate)), signed by $(openssl x509 -in "$CA_CRT" -noout -subject | sed 's/^subject=//')"
echo "make-cert: set PLATFORM_URL=https://$HOST in .env (plus :<port> if HTTPS_PORT is not 443), then make up"

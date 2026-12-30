#!/usr/bin/env bash
# =============================================================================
# generate-local-ca.sh — Local Dev PKI Generator (Root CA + SAN Server Cert)
# =============================================================================
# Generates a self-signed internal Root CA and a Caddy leaf certificate signed
# by that CA so `NODE_EXTRA_CA_CERTS=/certs/local-ca.crt` verifies TLS cleanly
# without EVER disabling certificate verification (`NODE_TLS_REJECT_UNAUTHORIZED=0`).
#
# Portable across OpenSSL 1.1/3.x (Linux) and LibreSSL 3.3+ (macOS).
# =============================================================================

set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

OUT_DIR="${REPO_ROOT}/certs"
N8N_DOMAIN="${N8N_DOMAIN:-n8n.local.test}"
MCP_DOMAIN="${MCP_DOMAIN:-mcp.local.test}"
INTERNAL_WILDCARD="${INTERNAL_WILDCARD:-*.acme.internal}"
CA_DAYS="${CA_DAYS:-3650}"
SERVER_DAYS="${SERVER_DAYS:-825}"
FORCE="false"

usage() {
  cat <<'EOF'
Usage: scripts/generate-local-ca.sh [OPTIONS]

Generate a local development Root CA and SAN server certificate for Caddy and
Node.js (`NODE_EXTRA_CA_CERTS`).

Options:
  --out-dir DIR        Output directory for generated certs (default: ./certs)
  --n8n-domain HOST    Primary n8n hostname (default: n8n.local.test)
  --mcp-domain HOST    MCP proxy hostname (default: mcp.local.test)
  --force              Overwrite existing CA/server key material
  -h, --help           Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out-dir)
      [ "$#" -ge 2 ] || { echo "ERROR: --out-dir requires a value" >&2; exit 1; }
      OUT_DIR="$2"
      shift 2
      ;;
    --n8n-domain)
      [ "$#" -ge 2 ] || { echo "ERROR: --n8n-domain requires a value" >&2; exit 1; }
      N8N_DOMAIN="$2"
      shift 2
      ;;
    --mcp-domain)
      [ "$#" -ge 2 ] || { echo "ERROR: --mcp-domain requires a value" >&2; exit 1; }
      MCP_DOMAIN="$2"
      shift 2
      ;;
    --force)
      FORCE="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

command -v openssl >/dev/null 2>&1 || {
  echo "ERROR: openssl is required but not installed." >&2
  exit 1
}

mkdir -p "${OUT_DIR}"

CA_KEY="${OUT_DIR}/local-ca.key"
CA_CRT="${OUT_DIR}/local-ca.crt"
CA_SRL="${OUT_DIR}/local-ca.srl"
SERVER_KEY="${OUT_DIR}/server.key"
SERVER_CRT="${OUT_DIR}/server.crt"

if [ "${FORCE}" != "true" ] && { [ -f "${CA_KEY}" ] || [ -f "${SERVER_KEY}" ]; }; then
  echo "ERROR: Existing key material found in ${OUT_DIR}." >&2
  echo "       Re-run with --force to regenerate certificates." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

CA_CNF="${TMP_DIR}/ca.cnf"
SERVER_CNF="${TMP_DIR}/server.cnf"
SERVER_EXT="${TMP_DIR}/server-ext.cnf"
SERVER_CSR="${TMP_DIR}/server.csr"

cat > "${CA_CNF}" <<'EOF'
[req]
default_bits       = 4096
prompt             = no
default_md         = sha256
distinguished_name = dn
x509_extensions    = v3_ca

[dn]
C  = US
O  = Acme Internal Dev PKI
OU = Automation Platform
CN = Acme Internal Dev Root CA

[v3_ca]
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints       = critical,CA:TRUE,pathlen:0
keyUsage               = critical,digitalSignature,cRLSign,keyCertSign
EOF

cat > "${SERVER_CNF}" <<EOF
[req]
default_bits       = 2048
prompt             = no
default_md         = sha256
distinguished_name = dn
req_extensions     = v3_req

[dn]
C  = US
O  = Acme Internal Dev PKI
OU = Automation Platform
CN = ${N8N_DOMAIN}

[v3_req]
basicConstraints = CA:FALSE
keyUsage         = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName   = @alt_names

[alt_names]
DNS.1 = ${N8N_DOMAIN}
DNS.2 = ${MCP_DOMAIN}
DNS.3 = ${INTERNAL_WILDCARD}
DNS.4 = localhost
IP.1  = 127.0.0.1
EOF

cat > "${SERVER_EXT}" <<EOF
[v3_req]
authorityKeyIdentifier = keyid,issuer
basicConstraints       = CA:FALSE
keyUsage               = critical,digitalSignature,keyEncipherment
extendedKeyUsage       = serverAuth
subjectAltName         = @alt_names

[alt_names]
DNS.1 = ${N8N_DOMAIN}
DNS.2 = ${MCP_DOMAIN}
DNS.3 = ${INTERNAL_WILDCARD}
DNS.4 = localhost
IP.1  = 127.0.0.1
EOF

echo "[1/4] Generating 4096-bit local Root CA..."
openssl genrsa -out "${CA_KEY}" 4096 >/dev/null 2>&1
openssl req -x509 -new -nodes \
  -key "${CA_KEY}" \
  -sha256 \
  -days "${CA_DAYS}" \
  -config "${CA_CNF}" \
  -extensions v3_ca \
  -out "${CA_CRT}"

echo "[2/4] Generating 2048-bit server key and CSR for ${N8N_DOMAIN}, ${MCP_DOMAIN}..."
openssl genrsa -out "${SERVER_KEY}" 2048 >/dev/null 2>&1
openssl req -new \
  -key "${SERVER_KEY}" \
  -config "${SERVER_CNF}" \
  -out "${SERVER_CSR}"

echo "[3/4] Signing server certificate with local Root CA..."
openssl x509 -req \
  -in "${SERVER_CSR}" \
  -CA "${CA_CRT}" \
  -CAkey "${CA_KEY}" \
  -CAcreateserial \
  -CAserial "${CA_SRL}" \
  -out "${SERVER_CRT}" \
  -days "${SERVER_DAYS}" \
  -sha256 \
  -extfile "${SERVER_EXT}" \
  -extensions v3_req >/dev/null 2>&1

chmod 0600 "${CA_KEY}" "${SERVER_KEY}"
chmod 0644 "${CA_CRT}" "${SERVER_CRT}"
rm -f "${CA_SRL}"

echo "[4/4] Verifying certificate chain..."
openssl verify -CAfile "${CA_CRT}" "${SERVER_CRT}"

cat <<EOF

Local PKI generated successfully in: ${OUT_DIR}
  - Root CA cert  : ${CA_CRT}  (mounted into containers as NODE_EXTRA_CA_CERTS)
  - Root CA key   : ${CA_KEY}  (keep private; never commit)
  - Server cert   : ${SERVER_CRT}
  - Server key    : ${SERVER_KEY}

Next steps:
  1. Add local host entries to /etc/hosts:
       127.0.0.1 ${N8N_DOMAIN} ${MCP_DOMAIN}
  2. Trust ${CA_CRT} in your local OS/browser trust store for dev UI access.
  3. Start the stack: docker compose up -d --build
EOF

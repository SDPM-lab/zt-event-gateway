#!/usr/bin/env bash
#
# gen-dev-certs.sh — generate the local development SPIRE agent x509pop certs.
#
# These certs let the bundled `docker compose up` stack bootstrap its SPIRE
# Agent against the SPIRE Server on the local `zt.local` trust domain. They are
# THROWAWAY DEV CREDENTIALS for a local trust domain — never reuse them in any
# real deployment, and never commit the generated *.pem files (they are
# .gitignore'd on purpose).
#
# Produces, under spiffe/certs/ :
#   agent-ca.key.pem  agent-ca.crt.pem  agent-ca.crt.srl   (the local CA)
#   agent.key.pem     agent.crt.pem                        (gateway agent leaf)
#
# The SPIRE Server's `ca_bundle_path` trusts agent-ca.crt.pem; the SPIRE Agent
# proves possession with agent.{crt,key}.pem via the x509pop NodeAttestor.
#
# Usage:
#   bash spiffe/certs/gen-dev-certs.sh          # generate if missing
#   bash spiffe/certs/gen-dev-certs.sh --force  # re-sign the agent leaf
#
# Idempotent: an existing CA is reused (the server binds to this exact CA and
# cannot hot-reload a new one). Delete agent-ca.{crt,key}.pem to rotate the CA.
set -euo pipefail

CERT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CA_KEY="${CERT_DIR}/agent-ca.key.pem"
CA_CRT="${CERT_DIR}/agent-ca.crt.pem"
CA_SRL="${CERT_DIR}/agent-ca.crt.srl"
AGENT_KEY="${CERT_DIR}/agent.key.pem"
AGENT_CRT="${CERT_DIR}/agent.crt.pem"
AGENT_CN="gateway-agent"
FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

command -v openssl >/dev/null || { echo "openssl not found" >&2; exit 1; }

# ── 1. CA (EC P-256, 10 years) ──────────────────────────────────────────────
if [ -f "$CA_CRT" ] && [ -f "$CA_KEY" ]; then
  echo "✔ CA exists, reusing ($(openssl x509 -in "$CA_CRT" -noout -subject))"
else
  echo "→ generating dev CA (EC P-256, 10 years)…"
  openssl ecparam -name prime256v1 -genkey -noout -out "$CA_KEY"
  openssl req -new -x509 -key "$CA_KEY" \
    -subj "/C=TW/O=ZT/CN=SPIRE Agent CA" \
    -days 3650 -out "$CA_CRT"
  echo "01" > "$CA_SRL"
  chmod 600 "$CA_KEY"
  echo "✔ wrote agent-ca.crt.pem + agent-ca.key.pem"
fi

# ── 2. Gateway agent leaf (x509pop needs keyUsage=digitalSignature) ─────────
if [ -f "$AGENT_CRT" ] && [ -f "$AGENT_KEY" ] && [ "$FORCE" -ne 1 ]; then
  echo "✔ agent.crt.pem exists, skipping (--force to regenerate)"
else
  echo "→ signing gateway agent cert (CN=${AGENT_CN})…"
  csr="$(mktemp)"; ext="$(mktemp)"
  openssl ecparam -name prime256v1 -genkey -noout -out "$AGENT_KEY" 2>/dev/null
  openssl req -new -key "$AGENT_KEY" -subj "/C=TW/O=ZT/CN=${AGENT_CN}" -out "$csr" 2>/dev/null
  cat > "$ext" <<'EOF'
keyUsage = critical, digitalSignature
basicConstraints = critical, CA:FALSE
subjectKeyIdentifier = hash
EOF
  openssl x509 -req -in "$csr" \
    -CA "$CA_CRT" -CAkey "$CA_KEY" \
    -CAcreateserial -CAserial "$CA_SRL" \
    -days 3650 -sha256 -extfile "$ext" \
    -out "$AGENT_CRT" 2>/dev/null
  rm -f "$csr" "$ext"
  chmod 600 "$AGENT_KEY"
  echo "✔ signed agent.crt.pem + agent.key.pem (CN=${AGENT_CN})"
fi

echo
echo "Done. Dev certs ready under spiffe/certs/ — you can now run 'docker compose up -d'."

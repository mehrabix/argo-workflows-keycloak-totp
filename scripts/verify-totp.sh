#!/usr/bin/env bash
# =============================================================================
# End-to-end live verification of the Keycloak TOTP login flow and Argo API.
#
# Requires:
#   - deployment from scripts/deploy.sh
#   - port-forwards running:
#       kubectl -n keycloak port-forward --address 127.0.0.1 svc/keycloak 30080:8080
#       kubectl -n argo port-forward --address 127.0.0.1 svc/argo-workflows-server 2746:2746
#
# Reads the generated test-user credentials from the Kubernetes Secret at
# runtime and never prints the password, TOTP secret, or tokens.
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

decode_secret() {
  local name="$1" key="$2"
  kubectl -n argo get secret "$name" -o jsonpath="{.data.${key}}" | base64 --decode
}

ARGO_TEST_USERNAME="$(decode_secret argo-user-credentials username)" \
ARGO_TEST_PASSWORD="$(decode_secret argo-user-credentials password)" \
python3 "$ROOT_DIR/scripts/verify_totp.py"

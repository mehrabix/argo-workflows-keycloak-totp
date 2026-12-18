#!/usr/bin/env bash
# =============================================================================
# Configure the Keycloak realm and test user using kcadm.sh inside the Keycloak
# pod. Secrets are read from Kubernetes Secrets created by scripts/deploy.sh.
#
# - TOTP policy: HmacSHA1, 6 digits, 30 second period, look-ahead window 1,
#   non-reusable codes.
# - CONFIGURE_TOTP required action enabled and default.
# - Test user `argo` created with the generated password and required action
#   CONFIGURE_TOTP (so the first login must enroll Google Authenticator).
# =============================================================================
set -euo pipefail

KEYCLOAK_NAMESPACE="keycloak"

decode_secret() {
  local namespace="$1" name="$2" key="$3"
  kubectl -n "$namespace" get secret "$name" -o jsonpath="{.data.${key}}" | base64 --decode
}

ADMIN_USER="$(decode_secret "$KEYCLOAK_NAMESPACE" keycloak-bootstrap-admin username)"
ADMIN_PASSWORD="$(decode_secret "$KEYCLOAK_NAMESPACE" keycloak-bootstrap-admin password)"

USERNAME="$(decode_secret argo argo-user-credentials username)"
USER_PASSWORD="$(decode_secret argo argo-user-credentials password)"
USER_EMAIL="$(decode_secret argo argo-user-credentials email)"
USER_FIRST_NAME="$(decode_secret argo argo-user-credentials first-name)"
USER_LAST_NAME="$(decode_secret argo argo-user-credentials last-name)"

kcadm() {
  kubectl -n "$KEYCLOAK_NAMESPACE" exec -i deploy/keycloak -- /opt/keycloak/bin/kcadm.sh "$@"
}

echo "  waiting for Keycloak admin login..."
logged_in=0
for _ in $(seq 1 60); do
  if kcadm config credentials \
    --server http://localhost:8080 \
    --realm master \
    --user "$ADMIN_USER" \
    --password "$ADMIN_PASSWORD" >/dev/null 2>&1; then
    logged_in=1
    break
  fi
  sleep 2
done
if [[ "$logged_in" != "1" ]]; then
  echo "failed to authenticate to Keycloak as admin" >&2
  exit 1
fi

echo "  waiting for realm 'argo'..."
realm_ready=0
for _ in $(seq 1 60); do
  if kcadm get realms/argo >/dev/null 2>&1; then
    realm_ready=1
    break
  fi
  sleep 2
done
if [[ "$realm_ready" != "1" ]]; then
  echo "Keycloak realm 'argo' was not imported" >&2
  exit 1
fi

echo "  ensuring TOTP policy and CONFIGURE_TOTP required action..."
kcadm update realms/argo \
  -s otpPolicyType=totp \
  -s otpPolicyAlgorithm=HmacSHA1 \
  -s otpPolicyDigits=6 \
  -s otpPolicyPeriod=30 \
  -s otpPolicyLookAheadWindow=1 \
  -s otpPolicyCodeReusable=false >/dev/null
kcadm update authentication/required-actions/CONFIGURE_TOTP \
  -r argo \
  -s enabled=true \
  -s defaultAction=true >/dev/null

user_id() {
  kcadm get users -r argo \
    -q username="$USERNAME" -q exact=true \
    --format csv --fields id 2>/dev/null | head -n 1 | tr -d '"\r'
}

USER_ID="$(user_id)"
if [[ -z "$USER_ID" || "$USER_ID" == "id" ]]; then
  echo "  creating test user '${USERNAME}' with required action CONFIGURE_TOTP..."
  kcadm create users -r argo \
    -s username="$USERNAME" \
    -s enabled=true \
    -s emailVerified=true \
    -s email="$USER_EMAIL" \
    -s firstName="$USER_FIRST_NAME" \
    -s lastName="$USER_LAST_NAME" \
    -s 'requiredActions=["CONFIGURE_TOTP"]' >/dev/null
  USER_ID="$(user_id)"
fi
if [[ -z "$USER_ID" || "$USER_ID" == "id" ]]; then
  echo "failed to create test user '${USERNAME}'" >&2
  exit 1
fi

# Keep the generated password in sync on re-runs.
kcadm set-password -r argo --username "$USERNAME" --new-password "$USER_PASSWORD" >/dev/null

# If the user has no OTP credential yet, ensure enrollment is required.
OTP_TYPES="$(kcadm get users/"$USER_ID"/credentials -r argo --format csv --fields type 2>/dev/null || true)"
if ! printf '%s\n' "$OTP_TYPES" | tr -d '"\r' | grep -qx 'otp'; then
  kcadm update users/"$USER_ID" -r argo \
    -s 'requiredActions=["CONFIGURE_TOTP"]' >/dev/null
fi

echo "  realm 'argo', client 'argo-workflows', and test user '${USERNAME}' configured."
echo "  test user password: stored in secret argo/argo-user-credentials"

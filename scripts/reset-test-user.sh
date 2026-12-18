#!/usr/bin/env bash
# =============================================================================
# Reset the test user's TOTP enrollment so the first-login QR page can be
# tested again. Deletes the user's OTP credential(s) and restores the
# CONFIGURE_TOTP required action. The password is left unchanged.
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

kcadm() {
  kubectl -n "$KEYCLOAK_NAMESPACE" exec -i deploy/keycloak -- /opt/keycloak/bin/kcadm.sh "$@"
}

kcadm config credentials \
  --server http://localhost:8080 \
  --realm master \
  --user "$ADMIN_USER" \
  --password "$ADMIN_PASSWORD" >/dev/null

USER_ID="$(kcadm get users -r argo \
  -q username="$USERNAME" -q exact=true \
  --format csv --fields id 2>/dev/null | head -n 1 | tr -d '"\r')"
if [[ -z "$USER_ID" || "$USER_ID" == "id" ]]; then
  echo "test user '${USERNAME}' not found" >&2
  exit 1
fi

CREDENTIALS_JSON="$(kcadm get users/"$USER_ID"/credentials -r argo)"
OTP_IDS="$(printf '%s' "$CREDENTIALS_JSON" | python3 -c '
import json, sys
data = json.load(sys.stdin)
for item in data:
    if item.get("type") == "otp" and item.get("id"):
        print(item["id"])
')"

for credential_id in $OTP_IDS; do
  kcadm delete users/"$USER_ID"/credentials/"$credential_id" -r argo >/dev/null
  echo "Deleted OTP credential ${credential_id} for user '${USERNAME}'."
done

kcadm update users/"$USER_ID" -r argo \
  -s 'requiredActions=["CONFIGURE_TOTP"]' >/dev/null
echo "Restored CONFIGURE_TOTP required action for user '${USERNAME}'."

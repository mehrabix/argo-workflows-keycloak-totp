#!/usr/bin/env bash
# =============================================================================
# Deploy Keycloak (with mandatory TOTP) and Argo Workflows (OIDC SSO).
#
# Steps:
#   1. Create namespaces and generated Kubernetes Secrets.
#   2. Render the Keycloak realm ConfigMap with the generated OIDC client secret.
#   3. Deploy PostgreSQL and Keycloak, wait for readiness.
#   4. Configure the Keycloak realm required action and the test user 'argo'.
#   5. Install/upgrade the official argo/argo-workflows Helm chart with SSO,
#      injecting hostAliases so the Argo server pod reaches Keycloak's NodePort.
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ARGO_NAMESPACE="argo"
KEYCLOAK_NAMESPACE="keycloak"
RELEASE_NAME="argo-workflows"
CHART_REPO_NAME="argo"
CHART_REPO_URL="https://argoproj.github.io/argo-helm"
CHART_NAME="argo-workflows"
CHART_VERSION="2.0.22"

for cmd in kubectl helm python3 base64; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "$cmd is required" >&2
    exit 1
  }
done

random_password() {
  python3 -c 'import secrets; print(secrets.token_urlsafe(24))'
}

random_hex() {
  python3 -c 'import secrets; print(secrets.token_hex(24))'
}

ensure_secret() {
  local namespace="$1" name="$2"
  shift 2
  if kubectl -n "$namespace" get secret "$name" >/dev/null 2>&1; then
    echo "  reusing existing secret ${namespace}/${name}"
  else
    kubectl -n "$namespace" create secret generic "$name" "$@" >/dev/null
    echo "  created secret ${namespace}/${name}"
  fi
}

echo "1/6 Creating namespaces and generated secrets..."
kubectl apply -f "$ROOT_DIR/k8s/keycloak/namespace.yaml" >/dev/null
kubectl create namespace "$ARGO_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

ensure_secret "$KEYCLOAK_NAMESPACE" keycloak-db \
  --from-literal=POSTGRES_DB=keycloak \
  --from-literal=POSTGRES_USER=keycloak \
  --from-literal="POSTGRES_PASSWORD=$(random_password)"

ensure_secret "$KEYCLOAK_NAMESPACE" keycloak-bootstrap-admin \
  --from-literal=username=admin \
  --from-literal="password=$(random_password)"

ensure_secret "$ARGO_NAMESPACE" argo-server-sso \
  --from-literal=client-id=argo-workflows \
  --from-literal="client-secret=$(random_hex)"

ensure_secret "$ARGO_NAMESPACE" argo-user-credentials \
  --from-literal=username=argo \
  --from-literal="password=$(random_password)" \
  --from-literal=email=argo@example.local \
  --from-literal=first-name=Argo \
  --from-literal=last-name=User

echo "2/6 Rendering Keycloak realm ConfigMap..."
CLIENT_SECRET="$(kubectl -n "$ARGO_NAMESPACE" get secret argo-server-sso -o jsonpath='{.data.client-secret}' | base64 --decode)"
RENDERED_REALM="$(mktemp)"
HOST_ALIASES_VALUES="$(mktemp)"
trap 'rm -f "$RENDERED_REALM" "$HOST_ALIASES_VALUES"' EXIT

python3 - "$ROOT_DIR/k8s/keycloak/realm.json" "$CLIENT_SECRET" "$RENDERED_REALM" <<'PY'
import sys

source, client_secret, destination = sys.argv[1:4]
text = open(source, encoding="utf-8").read()
if "__ARGO_OIDC_CLIENT_SECRET__" not in text:
    raise SystemExit("realm.json template placeholder missing")
text = text.replace("__ARGO_OIDC_CLIENT_SECRET__", client_secret)
open(destination, "w", encoding="utf-8").write(text)
PY

kubectl -n "$KEYCLOAK_NAMESPACE" create configmap keycloak-realm \
  --from-file=realm.json="$RENDERED_REALM" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

echo "3/6 Deploying PostgreSQL and Keycloak..."
kubectl apply -f "$ROOT_DIR/k8s/keycloak/postgres.yaml" >/dev/null
kubectl apply -f "$ROOT_DIR/k8s/keycloak/keycloak.yaml" >/dev/null
kubectl -n "$KEYCLOAK_NAMESPACE" rollout status statefulset/keycloak-postgres --timeout=240s
kubectl -n "$KEYCLOAK_NAMESPACE" rollout status deployment/keycloak --timeout=420s

echo "4/6 Configuring Keycloak realm and test user..."
"$ROOT_DIR/scripts/setup-keycloak.sh"

echo "5/6 Resolving node InternalIP for Argo -> Keycloak hostAliases..."
NODE_IP="${KEYCLOAK_NODE_IP:-$(kubectl get nodes -o json | python3 -c '
import json, sys
nodes = json.load(sys.stdin).get("items", [])
if not nodes:
    raise SystemExit("no nodes found")
addresses = nodes[0].get("status", {}).get("addresses", [])
print(next(a["address"] for a in addresses if a.get("type") == "InternalIP" and ":" not in a.get("address", "")))
')}"
echo "  keycloak.localhost -> ${NODE_IP}"

cat > "$HOST_ALIASES_VALUES" <<EOF
server:
  hostAliases:
    - ip: "${NODE_IP}"
      hostnames:
        - keycloak.localhost
EOF

echo "6/6 Installing/upgrading official Argo Workflows chart ${CHART_VERSION} with SSO..."
helm repo add "$CHART_REPO_NAME" "$CHART_REPO_URL" --force-update >/dev/null
helm repo update "$CHART_REPO_NAME" >/dev/null
helm upgrade --install "$RELEASE_NAME" "$CHART_REPO_NAME/$CHART_NAME" \
  --namespace "$ARGO_NAMESPACE" \
  --create-namespace \
  --version "$CHART_VERSION" \
  -f "$ROOT_DIR/helm/values.yaml" \
  -f "$HOST_ALIASES_VALUES" \
  --wait \
  --timeout 10m

kubectl -n "$ARGO_NAMESPACE" rollout status deployment/argo-workflows-server --timeout=180s
kubectl -n "$ARGO_NAMESPACE" rollout status deployment/argo-workflows-workflow-controller --timeout=180s

for _ in $(seq 1 60); do
  if [[ -n "$(kubectl -n "$ARGO_NAMESPACE" get secret argo-sso-user.service-account-token -o jsonpath='{.data.token}' 2>/dev/null || true)" ]]; then
    break
  fi
  sleep 1
done
if [[ -z "$(kubectl -n "$ARGO_NAMESPACE" get secret argo-sso-user.service-account-token -o jsonpath='{.data.token}' 2>/dev/null || true)" ]]; then
  echo "argo-sso-user.service-account-token was not populated" >&2
  exit 1
fi

if [[ "${DEPLOY_HORIZON:-1}" != "0" ]]; then
  echo "7/7 Deploying git-based Horizon WorkflowTemplate sync..."
  "$ROOT_DIR/scripts/deploy-horizon.sh"
fi

cat <<'EOF'

Keycloak + Argo Workflows SSO with mandatory TOTP is ready.

Start the port-forwards (two terminals, or run both in the background):
  kubectl -n keycloak port-forward --address 127.0.0.1 svc/keycloak 30080:8080
  kubectl -n argo port-forward --address 127.0.0.1 svc/argo-workflows-server 2746:2746

Test user (password is stored only in the Kubernetes Secret):
  kubectl -n argo get secret argo-user-credentials \
    -o go-template='{{range $k,$v := .data}}{{$k}}={{$v | base64decode}}{{"\n"}}{{end}}'

Verify the full TOTP flow end to end:
  ./scripts/verify-totp.sh

Open http://localhost:2746 and click Login with SSO.

Horizon WorkflowTemplates are synced from
https://github.com/mehrabix/argo-horizon-workflows (namespace argo).
Configure Secret argo/horizon-credentials for tasks that call the Horizon API.
EOF

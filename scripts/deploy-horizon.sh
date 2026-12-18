#!/usr/bin/env bash
# =============================================================================
# Deploy the git-based sync for Horizon Argo WorkflowTemplates.
#
# - Applies k8s/horizon/sync.yaml (git-sync + kubectl applier in namespace argo).
# - Optionally creates argo/horizon-credentials when HORIZON_URL,
#   HORIZON_USERNAME and HORIZON_PASSWORD are provided in the environment.
#   Secret values are never written to git or printed.
# - Waits for all 141 horizon-git-sync-managed WorkflowTemplates to appear.
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARGO_NAMESPACE="argo"
EXPECTED_TEMPLATES=141

kubectl apply -f "$ROOT_DIR/k8s/horizon/sync.yaml" >/dev/null

if [[ -n "${HORIZON_URL:-}" && -n "${HORIZON_USERNAME:-}" && -n "${HORIZON_PASSWORD:-}" ]]; then
  kubectl -n "$ARGO_NAMESPACE" create secret generic horizon-credentials \
    --from-literal="url=${HORIZON_URL}" \
    --from-literal="username=${HORIZON_USERNAME}" \
    --from-literal="password=${HORIZON_PASSWORD}" \
    --from-literal="domain=${HORIZON_DOMAIN:-}" \
    --from-literal="verify_ssl=${HORIZON_VERIFY_SSL:-true}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "Configured Secret ${ARGO_NAMESPACE}/horizon-credentials"
else
  echo "HORIZON_URL/HORIZON_USERNAME/HORIZON_PASSWORD not set; skipping Secret ${ARGO_NAMESPACE}/horizon-credentials."
  echo "Tasks that call the Horizon API will fail until that Secret is created."
fi

kubectl -n "$ARGO_NAMESPACE" rollout status deployment/horizon-template-sync --timeout=600s

for _ in $(seq 1 60); do
  count="$(kubectl -n "$ARGO_NAMESPACE" get workflowtemplates \
    -l app.kubernetes.io/managed-by=horizon-git-sync \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | wc -w | tr -d ' ')"
  if [[ -n "$count" && "$count" -ge "$EXPECTED_TEMPLATES" ]]; then
    echo "Synced ${count} Horizon WorkflowTemplates from git."
    exit 0
  fi
  sleep 2
done

echo "Timed out waiting for ${EXPECTED_TEMPLATES} Horizon WorkflowTemplates (found ${count:-0})." >&2
echo "Check: kubectl -n ${ARGO_NAMESPACE} logs deployment/horizon-template-sync --all-containers" >&2
exit 1

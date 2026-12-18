#!/usr/bin/env bash
# =============================================================================
# Submit the smoke-test workflow, wait for completion, print its logs, and
# delete the completed Workflow resource.
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="argo"

kubectl -n "$NAMESPACE" create -f "$ROOT_DIR/workflows/smoke-test.yaml"
WF="$(kubectl -n "$NAMESPACE" get workflows \
  --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{.items[-1].metadata.name}')"
echo "Waiting for workflow ${WF} to succeed..."
kubectl -n "$NAMESPACE" wait \
  --for=jsonpath='{.status.phase}'=Succeeded \
  workflow/"$WF" --timeout=240s

echo "Workflow ${WF} logs:"
kubectl -n "$NAMESPACE" logs \
  -l "workflows.argoproj.io/workflow=${WF}" -c main --tail=-1

echo "Deleting completed workflow ${WF}..."
kubectl -n "$NAMESPACE" delete workflow "$WF" --wait=false >/dev/null
echo "Smoke test succeeded."

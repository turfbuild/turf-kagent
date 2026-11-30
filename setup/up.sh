#!/usr/bin/env bash
# Everything, in order, on the cluster kubectl points at: Knative, the Restate
# operator, kagent, the Secrets, then Turf and the agent. Each step is safe to
# run again. VARIANT=by-reference applies manifests/turf-by-reference and
# manifests/kagent-by-reference in place of manifests/turf and manifests/kagent
# (README, "The configuration by reference").
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
variant=${VARIANT:+-$VARIANT}
[ -d "$here/manifests/turf$variant" ] || { echo "no variant ${VARIANT}: manifests/turf$variant does not exist" >&2; exit 1; }
context=$(kubectl config current-context)
case "$context" in
  kind-*) ;;
  *) [ "${FORCE:-}" = 1 ] || { echo "refusing to install on $context, which is not a kind cluster; set FORCE=1 to go ahead" >&2; exit 1; } ;;
esac
echo "Installing on $context"

"$here/setup/knative.sh"
"$here/setup/restate-operator.sh"
"$here/setup/kagent.sh"
"$here/setup/secrets.sh"

# restate-server first: the engine checks its version at start, and the
# operator registers the engine with it.
kubectl apply -f "$here/manifests/turf/namespace.yaml" -f "$here/manifests/turf/restate-cluster.yaml"
kubectl wait --for=condition=Ready --timeout=300s restatecluster/turf
kubectl rollout status statefulset/restate -n turf --timeout=300s
kubectl apply -k "$here/manifests/turf$variant"
kubectl wait --for=condition=Available --timeout=300s deployment/turf-mcp-server -n turf
kubectl wait --for=condition=Available --timeout=300s deployment/turf-console -n turf
kubectl wait --for=condition=Ready --timeout=300s restatedeployment/turf-engine -n turf

kubectl apply -k "$here/manifests/kagent$variant"
for server in turf opentofu-registry; do
  kubectl wait --for=condition=Accepted --timeout=120s "remotemcpserver/$server" -n kagent
done
kubectl wait --for=condition=Ready --timeout=300s agent/turf -n kagent
kubectl get agent turf -n kagent

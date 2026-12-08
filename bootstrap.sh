#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

CLUSTER_NAME="${CLUSTER_NAME:-todoapp-helm}"
CONTEXT="kind-${CLUSTER_NAME}"
CHART=.infrastructure/helm-chart/todoapp
IMAGE_REPOSITORY="${IMAGE_REPOSITORY:-todoapp}"
IMAGE_TAG="${IMAGE_TAG:-helm}"
for tool in docker kind kubectl helm; do
  command -v "$tool" >/dev/null || { echo "Missing prerequisite: $tool" >&2; exit 1; }
done
docker info >/dev/null
mkdir -p /tmp/todoapp-helm
if ! grep -Fxq "$CLUSTER_NAME" <<< "$(kind get clusters)"; then
  kind create cluster --name "$CLUSTER_NAME" --config cluster.yml --wait 180s
else
  # Resume this exercise's nodes if they were stopped to free local resources.
  while IFS= read -r node; do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$node")" != true ]]; then
      docker start "$node"
    fi
  done < <(kind get nodes --name "$CLUSTER_NAME")
fi
# Wait for API caches as well as the process when resuming stopped nodes.
for attempt in {1..30}; do
  if kubectl --context "$CONTEXT" --request-timeout=5s get --raw=/readyz >/dev/null 2>&1; then
    break
  fi
  if [[ "$attempt" -eq 30 ]]; then
    echo "Kubernetes API did not become ready" >&2
    exit 1
  fi
  sleep 2
done
# Every operation targets this cluster explicitly, even when another context is active.
kubectl --context "$CONTEXT" wait --for=condition=Ready nodes --all --timeout=180s
kubectl --context "$CONTEXT" get nodes --show-labels
kubectl --context "$CONTEXT" get nodes -o custom-columns=NAME:.metadata.name,TAINTS:.spec.taints
kubectl --context "$CONTEXT" taint nodes -l app=mysql app=mysql:NoSchedule --overwrite

docker build --build-arg PYTHON_VERSION=3.11-slim -t "${IMAGE_REPOSITORY}:${IMAGE_TAG}" src
kind load docker-image "${IMAGE_REPOSITORY}:${IMAGE_TAG}" --name "$CLUSTER_NAME"

kubectl --context "$CONTEXT" apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.8.0/components.yaml
# kind uses self-signed kubelet certificates; this flag is for local clusters only.
kubectl --context "$CONTEXT" -n kube-system patch deployment metrics-server --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
kubectl --context "$CONTEXT" apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.14.1/deploy/static/provider/kind/deploy.yaml
# The controller hostPorts must land on the node mapped to localhost.
kubectl --context "$CONTEXT" -n ingress-nginx patch deployment ingress-nginx-controller \
  --type=merge -p '{"spec":{"template":{"spec":{"nodeSelector":{"ingress-ready":"true"}}}}}'
kubectl --context "$CONTEXT" -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=300s
kubectl --context "$CONTEXT" -n kube-system rollout status deployment/metrics-server --timeout=180s

helm dependency build "$CHART"
helm lint "$CHART" --strict
# Optional Helm arguments (e.g. -f /path/to/private-values.yaml) are forwarded.
helm upgrade --install todoapp "$CHART" --kube-context "$CONTEXT" \
  --namespace default --set-string "image.repository=${IMAGE_REPOSITORY}" \
  --set-string "image.tag=${IMAGE_TAG}" --wait --timeout 10m "$@"
APP_NAMESPACE="$(kubectl --context "$CONTEXT" get deployment -A --field-selector metadata.name=todoapp -o jsonpath='{.items[0].metadata.namespace}')"
MYSQL_NAMESPACE="$(kubectl --context "$CONTEXT" get statefulset -A --field-selector metadata.name=mysql -o jsonpath='{.items[0].metadata.namespace}')"
kubectl --context "$CONTEXT" -n "$MYSQL_NAMESPACE" rollout status statefulset/mysql --timeout=300s
kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" rollout status deployment/todoapp --timeout=300s
# HPA owns replicas; wait for its minimum even on a fresh install.
MIN_REPLICAS="$(kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" get hpa todoapp -o jsonpath='{.spec.minReplicas}')"
for attempt in {1..90}; do
  READY_REPLICAS="$(kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" get deployment todoapp -o jsonpath='{.status.readyReplicas}')"
  if (( ${READY_REPLICAS:-0} >= MIN_REPLICAS )); then
    break
  fi
  if [[ "$attempt" -eq 90 ]]; then
    echo "Application did not reach the HPA minimum of $MIN_REPLICAS ready replicas" >&2
    exit 1
  fi
  sleep 2
done
kubectl --context "$CONTEXT" get all,cm,secret,ing -A > output.log
cat output.log

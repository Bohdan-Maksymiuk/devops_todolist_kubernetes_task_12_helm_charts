#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

CLUSTER_NAME="${CLUSTER_NAME:-todoapp-helm}"
CONTEXT="kind-${CLUSTER_NAME}"
CHART=helm-chart/todoapp
RELEASE_NAME=todoapp
RELEASE_SELECTOR="app.kubernetes.io/instance=${RELEASE_NAME}"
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
METRICS_PATCH='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
kubectl --context "$CONTEXT" -n kube-system patch deployment metrics-server --type=json -p "$METRICS_PATCH"
kubectl --context "$CONTEXT" apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.14.1/deploy/static/provider/kind/deploy.yaml
# The controller hostPorts must land on the node mapped to localhost.
INGRESS_PATCH='{"spec":{"template":{"spec":{"nodeSelector":{"ingress-ready":"true"}}}}}'
kubectl --context "$CONTEXT" -n ingress-nginx patch deployment ingress-nginx-controller --type=merge -p "$INGRESS_PATCH"
kubectl --context "$CONTEXT" -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=300s
kubectl --context "$CONTEXT" -n kube-system rollout status deployment/metrics-server --timeout=180s

helm dependency build "$CHART"
helm lint "$CHART" --strict
# Optional Helm arguments (e.g. -f /path/to/private-values.yaml) are forwarded.
HELM_ARGS=(
  upgrade --install "$RELEASE_NAME" "$CHART" --kube-context "$CONTEXT"
  --namespace default --set-string "image.repository=${IMAGE_REPOSITORY}"
  --set-string "image.tag=${IMAGE_TAG}" --wait --timeout 10m
)
helm "${HELM_ARGS[@]}" "$@"
# Discover the release's actual resource names and namespaces from chart labels.
APP_RESOURCE="$(kubectl --context "$CONTEXT" get deployment -A -l "$RELEASE_SELECTOR" -o jsonpath='{.items[0].metadata.namespace}/{.items[0].metadata.name}')"
MYSQL_RESOURCE="$(kubectl --context "$CONTEXT" get statefulset -A -l "$RELEASE_SELECTOR" -o jsonpath='{.items[0].metadata.namespace}/{.items[0].metadata.name}')"
APP_NAMESPACE="${APP_RESOURCE%/*}"
APP_NAME="${APP_RESOURCE#*/}"
MYSQL_NAMESPACE="${MYSQL_RESOURCE%/*}"
MYSQL_NAME="${MYSQL_RESOURCE#*/}"
HPA_NAME="$(kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" get hpa -l "$RELEASE_SELECTOR" -o jsonpath='{.items[0].metadata.name}')"
kubectl --context "$CONTEXT" -n "$MYSQL_NAMESPACE" rollout status "statefulset/$MYSQL_NAME" --timeout=300s
kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" rollout status "deployment/$APP_NAME" --timeout=300s
# HPA owns replicas; wait for its minimum even on a fresh install.
MIN_REPLICAS="$(kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" get hpa "$HPA_NAME" -o jsonpath='{.spec.minReplicas}')"
for attempt in {1..90}; do
  READY_REPLICAS="$(kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" get deployment "$APP_NAME" -o jsonpath='{.status.readyReplicas}')"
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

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
fi
# Every operation targets this cluster explicitly, even when another context is active.
kubectl --context "$CONTEXT" wait --for=condition=Ready nodes --all --timeout=180s
kubectl --context "$CONTEXT" get nodes --show-labels
kubectl --context "$CONTEXT" get nodes -o custom-columns=NAME:.metadata.name,TAINTS:.spec.taints
kubectl --context "$CONTEXT" taint nodes -l app=mysql app=mysql:NoSchedule --overwrite

docker build --build-arg PYTHON_VERSION=3.11 -t "${IMAGE_REPOSITORY}:${IMAGE_TAG}" src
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
kubectl --context "$CONTEXT" get all,cm,secret,ing -A > output.log
cat output.log

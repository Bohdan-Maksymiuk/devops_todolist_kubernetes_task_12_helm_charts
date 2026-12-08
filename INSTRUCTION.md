# Deploy and validate the Helm charts

## Prerequisites

Install Docker (running), kind, Helm 3 or 4, and kubectl compatible with the
Kubernetes version bundled with kind. Allow Docker at least 8 GiB of memory for
this cluster, plus resources for any other running clusters. Ports 8080, 8443,
and 30017 must be available on localhost. Internet access is needed for images
and the pinned ingress-nginx and metrics-server manifests.

## Deploy

From the repository root:

```sh
./bootstrap.sh
```

This creates `kind-todoapp-helm` from `cluster.yml` unless it already exists
(and resumes its Docker containers if they were stopped),
prints node labels and taints, and taints MySQL nodes with
`app=mysql:NoSchedule`. It builds the application from `src` using Python 3.11 slim,
loads the image into kind, installs metrics-server and ingress-nginx, builds the
local MySQL chart dependency, and installs/upgrades the `todoapp` Helm release.
It waits for readiness and saves the actual output of
`kubectl get all,cm,secret,ing -A` to `output.log`. The named
`kind-todoapp-helm` cluster may be reused; other existing clusters are not used.
The application is available at <http://localhost:8080> through ingress, or
<http://localhost:30017> through the NodePort.

Defaults are for this local exercise. Secret values in both charts are plaintext
inputs which the templates encode into Secret `data` using `range`. Supply
private overrides without committing them:

```sh
./bootstrap.sh -f /absolute/path/to/private-values.yaml
```

Keep `secrets.DB_NAME`, `secrets.DB_USER`, and `secrets.DB_PASSWORD` consistent with
`mysql.secrets.MYSQL_DATABASE`, `mysql.secrets.MYSQL_USER`, and
`mysql.secrets.MYSQL_PASSWORD`. When changing `mysql.namespace`, also change
`secrets.DB_HOST` to `mysql-0.mysql.<rendered-namespace>.svc.cluster.local`.
Namespace and service-account names automatically receive their chart-name
prefix unless the configured value is already prefixed (or equals the chart
name). For example, `namespace=staging`, `mysql.namespace=staging`, and
`serviceAccount.name=reader` render as `todoapp-staging`, `mysql-staging`, and
`todoapp-reader`. Defaults keep the namespaces `todoapp` and `mysql`.
The chart owns its namespaces; install it only into dedicated namespaces.

The canonical charts live in `helm-chart/todoapp`. The
`.infrastructure/helm-chart` symlink preserves compatibility with the existing
upstream validation workflow, which still reads the old location.

## Check templates and configuration

```sh
helm lint helm-chart/todoapp --strict
helm lint helm-chart/todoapp/charts/mysql --strict
helm template todoapp helm-chart/todoapp
bash -n bootstrap.sh
```

The parent values configure image, secrets, resource requests/limits, rolling
updates, node affinity, HPA replica bounds and CPU/memory targets, PV capacity,
PVC storage, and the service account. MySQL values configure its namespace,
image, secrets, replicas, storage, affinity, tolerations, and resources. Override
subchart settings through `mysql` in a parent values file.

## Validate the running cluster

```sh
kubectl --context kind-todoapp-helm get nodes --show-labels
kubectl --context kind-todoapp-helm get nodes -o custom-columns=NAME:.metadata.name,TAINTS:.spec.taints
kubectl --context kind-todoapp-helm -n mysql get pods,pvc -o wide
kubectl --context kind-todoapp-helm -n todoapp get pods,pvc,hpa,svc,ing -o wide
kubectl --context kind-todoapp-helm get pv
kubectl --context kind-todoapp-helm -n todoapp rollout status deployment/todoapp
kubectl --context kind-todoapp-helm -n mysql rollout status statefulset/mysql
kubectl --context kind-todoapp-helm top pods -n todoapp
curl --fail http://localhost:8080/api/health
curl --fail http://localhost:8080/api/ready
curl --fail http://localhost:30017/api/health
kubectl --context kind-todoapp-helm auth can-i get secret/todoapp-secret --as=system:serviceaccount:todoapp:todoapp-secrets-reader -n todoapp
kubectl --context kind-todoapp-helm auth can-i delete secrets --as=system:serviceaccount:todoapp:todoapp-secrets-reader -n todoapp
python3 .github/workflows/scripts/validate-output.py
```

Expect two ready MySQL pods on MySQL-labeled nodes, at least two ready application
pods on app-labeled nodes, bound PVCs, HPA CPU/memory measurements, HTTP 200
responses, and `yes`/`no` for the two RBAC checks. Metrics may need a minute after
startup. The upstream log validator should report every condition as `True`.
Run `./bootstrap.sh` again to verify that upgrading the same release succeeds.

MySQL replicas are independent database instances for this exercise; replication
and automatic failover are not configured. All application pods deliberately
connect to `mysql-0`, not to a service that balances between those instances.
The app uses Django's development server. The app hostPath PV is specific to
kind: `/tmp/todoapp-helm` on the host is mounted into the app worker. It is not
portable shared storage. MySQL PVCs use kind's default local-path provisioner.
Changing MySQL initialization secrets does not update users in existing data;
use SQL to rotate them or recreate disposable storage.

## Clean up

```sh
kind delete cluster --name todoapp-helm
```

This removes only this exercise's cluster. The host directory
`/tmp/todoapp-helm` remains until explicitly removed.

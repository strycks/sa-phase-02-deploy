# sa-phase-02-deploy

GitOps deployment of [sa-phase-02](https://github.com/14m6d4/sa-phase-02) on a 3-node k3s cluster in the homelab,
for a live demo: kill a node or the PostgreSQL primary during a hot sale and watch the system recover.

This repository is the demo stage only. Every measured number of the project comes from the Docker Compose
topology in sa-phase-02; nothing measured here replaces those results.

## Topology

- 3 OpenStack VMs (6 vCPU, 10 GB RAM, 40 GB disk each), every one a k3s server: control plane, embedded etcd,
  and workloads. Any one node can die.
- PostgreSQL: CloudNativePG, 3 instances. Kafka: Strimzi, 3 brokers. Redis: 3 instances under Sentinel.
- Argo CD syncs this repository (read-only deploy key).
- Images: sa-phase-02's CI publishes each main commit to `ghcr.io/14m6d4/sa-phase-02/<service>:<full SHA>`;
  Argo CD Image Updater commits the newest tag to `overlays/demo` (its own write deploy key), and Argo CD
  rolls it out. `./demo.sh pipeline` follows a change through every stage.
- Secrets: SealedSecrets in `secrets/`, opened in the cluster by the Sealed Secrets controller.

The homelab disks are mdadm RAID1 HDDs with no write cache, so etcd runs with `unsafe-no-fsync` and relaxed
timeouts. That is a demo-only setting: never copy it to a real cluster. PostgreSQL keeps fsync on.

## The demo

[`docs/demo-runbook.md`](docs/demo-runbook.md): checklist, script, expected numbers and fallbacks. Every
command is a `./demo.sh` subcommand; `./demo.sh help` lists them.

## Setup

```sh
scripts/homelab-wizard.sh   # OpenStack project, network and the 3 VMs; writes homelab.env
export KUBECONFIG=~/.kube/k3s-demo.yaml
scripts/bootstrap.sh        # Argo CD, repository access, the sealing key, then the root Application
scripts/sealing-key.sh backup   # once the controller runs: keep its key off the cluster
```

The operations UIs, by name on the gateway's virtual IP (`base/gateway/tools.conf`; DNS A records to
10.10.30.131, LAN and Tailscale only):

| Name | What | Login |
| --- | --- | --- |
| http://grafana.strycks.dpdns.org | Dashboards: Failover (home), Hot sale, CloudNativePG | none to view; admin in Secret `monitoring/grafana-admin` |
| http://prometheus.strycks.dpdns.org | Metrics and targets | none |
| http://jaeger.strycks.dpdns.org | Traces through the gateway and services | none |
| http://argocd.strycks.dpdns.org | Applications, sync history, Image Updater's commits | `admin`, see `bootstrap.sh`'s last lines |

## Layout

| Path | What | Synced by |
| --- | --- | --- |
| `argocd/values.yaml` | Argo CD's own Helm values, including the kube-vip Service health check | `helm` (`bootstrap.sh`) |
| `apps/root.yaml` | App of apps, applied once by `bootstrap.sh` | `kubectl apply` |
| `apps/children/` | One Application per component, ordered by sync wave | Argo CD (`root`) |
| `infra/` | CloudNativePG cluster, Strimzi Kafka, Redis, Jaeger | Argo CD (`infra`) |
| `base/` | Gateway and the five services | via `overlays/demo` |
| `overlays/demo/` | Replica counts and env of the demo | Argo CD (`ticket`) |
| `observability/` | Grafana dashboards: Failover (home), Hot sale, CloudNativePG | Argo CD (`observability`) |
| `k3s/` | k3s settings for every node (faster dead-node detection) | `scripts/k3s-tune.sh` |
| `lb/` | kube-vip: the gateway's virtual IP 10.120.0.100 (floating IP 10.10.30.131) | Argo CD (`kube-vip`) |
| `secrets/` | SealedSecrets: database passwords and init SQL, signing keys, Grafana admin, Image Updater's key | Argo CD (`secrets`) |
| `apps/children/image-updater*.yaml` | Image Updater and the images it keeps current | Argo CD (`root`) |
| `scripts/` | Wizard, bootstrap, Secrets, sealing key, generators | by hand |

`base/gateway/`, the four Spring manifests in `base/` and `observability/dashboards/` are generated
(`sync-gateway.sh`, `render-base.sh`, `dashboards.py`):
edit the scripts, not the files. Secrets enter git only sealed: `scripts/secrets.sh` writes `secrets/`.

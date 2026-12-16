# sa-phase-02-deploy

GitOps deployment of [sa-phase-02](https://github.com/14m6d4/sa-phase-02) on a 3-node k3s cluster in the homelab,
for a live demo: kill a node or the PostgreSQL primary during a hot sale and watch the system recover.

This repository is the demo stage only. Every measured number of the project comes from the Docker Compose
topology in sa-phase-02; nothing measured here replaces those results.

## Topology

- 3 OpenStack VMs (6 vCPU, 10 GB RAM, 40 GB disk each), every one a k3s server: control plane, embedded etcd,
  and workloads. Any one node can die.
- PostgreSQL: CloudNativePG, 3 instances. Kafka: Strimzi, 1 broker (3 later). Redis: 1 instance (Sentinel later).
- Argo CD syncs this repository (read-only deploy key).

The homelab disks are mdadm RAID1 HDDs with no write cache, so etcd runs with `unsafe-no-fsync` and relaxed
timeouts. That is a demo-only setting: never copy it to a real cluster. PostgreSQL keeps fsync on.

## The demo

[`docs/demo-runbook.md`](docs/demo-runbook.md): checklist, script, expected numbers and fallbacks. Every
command is a `./demo.sh` subcommand; `./demo.sh help` lists them.

## Setup

```sh
scripts/homelab-wizard.sh   # OpenStack project, network and the 3 VMs; writes homelab.env
scripts/images.sh           # build the service images from ../sa-phase-02 and import them on every node
export KUBECONFIG=~/.kube/k3s-demo.yaml
scripts/bootstrap.sh        # Argo CD, repository access, Secrets, then the root Application
```

Grafana: `kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80`, then http://localhost:3000 (no
login to view; the admin password is in Secret `monitoring/grafana-admin`).

## Layout

| Path | What | Synced by |
| --- | --- | --- |
| `apps/root.yaml` | App of apps, applied once by `bootstrap.sh` | `kubectl apply` |
| `apps/children/` | One Application per component, ordered by sync wave | Argo CD (`root`) |
| `infra/` | CloudNativePG cluster, Strimzi Kafka, Redis, Jaeger | Argo CD (`infra`) |
| `base/` | Gateway and the five services | via `overlays/demo` |
| `overlays/demo/` | Replica counts and env of the demo | Argo CD (`ticket`) |
| `observability/` | Grafana dashboards: Failover (home), Hot sale, CloudNativePG | Argo CD (`observability`) |
| `k3s/` | k3s settings for every node (faster dead-node detection) | `scripts/k3s-tune.sh` |
| `lb/` | kube-vip: the gateway's virtual IP 10.120.0.100 (floating IP 10.10.30.131) | Argo CD (`kube-vip`) |
| `scripts/` | Wizard, image build, bootstrap, Secrets, generators | by hand |

`base/gateway/`, the four Spring manifests in `base/` and `observability/dashboards/` are generated
(`sync-gateway.sh`, `render-base.sh`, `dashboards.py`):
edit the scripts, not the files. Secrets never enter git: `scripts/secrets.sh` creates them in the cluster.

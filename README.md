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

## Setup

```sh
scripts/homelab-wizard.sh   # walks you through the OpenStack project, network and VMs; writes homelab.env
```

Planned layout, filled in as the cluster comes up:

```
apps/            Argo CD app-of-apps
base/            the 6 services (Kustomize)
infra/           CloudNativePG, Strimzi, Redis, Secrets
overlays/demo/   replica counts and env for the demo
demo.sh          fault sequence and invariant check
```

# Demo runbook

A live hot sale on the 3-node k3s cluster: kill a whole server mid-sale, show the system carry on, push a
change through git, then prove no Seat was sold twice. About 10 minutes. Every expected number below comes
from a rehearsal on this cluster (dates in the table); none of them is a phase 2 measurement, which all come
from the Compose topology in sa-phase-02.

## Before the presentation (T-60 min)

1. VMs up (from `hl-server`, admin credentials sourced): `export OS_PROJECT_NAME=sa-phase-2; openstack server
   start k3s-1 k3s-2 k3s-3`. Give them 15 minutes on the HDD.
2. Health, from `~/Documents/sa-phase-02-deploy`, with `export KUBECONFIG=~/.kube/k3s-demo.yaml`:
   - `./demo.sh status`: 3 nodes Ready, every pod `1/1`.
   - `kubectl -n argocd get applications`: all 7 `Synced` and `Healthy`.
3. Port-forwards, each in its own terminal (keep them open):
   - `kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80`: http://localhost:3000 opens on the
     Failover dashboard. Add `?kiosk` to the URL for full screen.
   - `kubectl -n argocd port-forward svc/argocd-server 8443:80`: http://localhost:8443, user `admin`,
     password: `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`.
4. Put the PostgreSQL primary on the node you will kill (never k3s-1: k6 and kubectl talk to it):
   `./demo.sh promote 2`.
5. A fresh Event: `./demo.sh seed 10` (any RUN number not used yet). Waits until catalogue lists it.
6. **Record a backup video** of one full run (steps 2-6 below) in case the live one goes wrong.

## Screen layout

| Where | What |
| --- | --- |
| Left half | Grafana, Failover dashboard (kiosk) |
| Right top | Terminal: `./demo.sh watch` (one line a second: nodes, primaries, ready pods, a live request) |
| Right bottom | Terminal for the commands |
| Browser tab | Argo CD, application `ticket` (the tree of Deployments and pods) |

## The script

| # | Do | Say | Expect |
| --- | --- | --- | --- |
| 1 | Show Argo CD's app tree | "Everything in this cluster comes from git. Three servers; every tier has a copy on another server: PostgreSQL 3 instances, Kafka 3 brokers, Redis under Sentinel, two of each service." | 7 apps Synced/Healthy |
| 2 | `./demo.sh sale 10 50` | "A hot sale: 5,000 Seats, 50 buyers arriving per second, through the Waiting Room." | ~1 min of logins, then Requests and Orders rise on Grafana |
| 3 | At about 1:00 of the sale: `./demo.sh kill-node 2` | "I pull the power on the server holding the database primary. Not a container: the whole VM." | watch: `k3s-2:DOWN` after ~16 s; sales/identity go 0/2 while there is no primary; a new primary, then back to 2/2 |
| 4 | Point at the watch and Grafana | "Kubernetes noticed in 16 seconds. CloudNativePG promoted a standby that already had every committed write, because one standby is synchronous." | 5xx spike, then back to 0 |
| 5 | `./demo.sh scale-sales 3` | "A change, the GitOps way: I don't touch the cluster, I push to git. Argo CD applies it." | Argo CD shows a 3rd sales pod within ~10 s; it is ready a few minutes later (JVM on this disk) |
| 6 | When the sale has ended and ~2 more minutes passed: `./demo.sh check 10` | "The question that matters: did we sell any Seat twice, lose a payment, or leave a charge un-voided?" | the 11 invariants, all `0` |
| 7 | Close | The honest limits (below) | |

After the demo: `./demo.sh scale-sales 2`, `./demo.sh start-node 2`, then `./demo.sh rejoin-node 2` once
it answers SSH (about 1.5 min). The node is back in ~3 minutes; PostgreSQL, Kafka and Redis on it catch up
by themselves.

## Expected numbers (rehearsals)

| Rehearsal | Result |
| --- | --- |
| PostgreSQL primary pod killed mid-sale (2026-12-15, Kafka and Redis single) | new primary after 38 s; 0.98% of 119,182 requests failed; 0 invariant violations; 142 Orders Paid in the database, 140 seen as paid by k6 (2 replies lost during the failover, no Order) |
| Whole node `k3s-2` hard-killed mid-sale, holding the PostgreSQL primary and a Kafka broker (2026-12-16) | NotReady after 16 s; failover started at 47 s (the operator restarted once while etcd elected a new leader); 0.39% of 130,534 requests failed; 0 invariant violations |
| Rejoin of the killed node | old etcd member removed, new one added and promoted to voter within 40 s of k3s starting |
| GitOps change (`scale-sales 3`) | Argo CD applied it 10 s after the push; the new pod was ready ~4 min later |

## If something goes wrong

| Symptom | Do |
| --- | --- |
| `watch` prints "Kubernetes API unreachable" for a few seconds after the kill | Expected: etcd is electing a leader. Keep talking; it comes back. |
| sales stays 0/2 for more than ~90 s after the kill | `kubectl -n ticket get cluster ticket-db`; if the primary did not move, `./demo.sh promote 1` (k3s-1's instance). |
| k6 output stops or errors | It runs in the background; switch to the backup video for the rest, then run `./demo.sh check` live anyway. |
| A pod stuck `Terminating` on the dead node | Normal until the node is back; the cluster has replaced it elsewhere. |
| Grafana blank | The port-forward died: restart it (step 3). |

## The honest limits (say them before someone asks)

- **One physical server.** The 3 VMs share one DL380 and one RAID1 of HDDs: this survives the loss of a
  server, not of the machine.
- **The disk.** fdatasync p99 is 388 ms (fio, 2026-12-15), so failover, pod starts and throughput are slow:
  only ~110-140 buyers pay in 3 minutes. The point of the demo is the 0 violations, not the speed.
- **etcd runs with `unsafe-no-fsync`** because of that disk: a demo-only setting, which is why a hard-killed
  node rejoins with a fresh etcd member.
- **The gateway address.** k6 talks to k3s-1's IP; a virtual IP in front of the three gateways is the next
  step.

## Likely questions

- *Why does sales go 0/2 when only one server died?* Its readiness includes the database (ADR 0001, fail
  fast): with no primary for a few seconds, both instances report not ready and the gateway answers 503
  instead of hanging. It is the designed behaviour.
- *Could a write acknowledged before the kill be lost?* Not while a standby is up: one standby is
  synchronous (`ANY 1`), so a commit returns only once a second server has it. With no standby left, the
  primary keeps writing (not strict), as in ADR 0007.
- *Why Kubernetes for a course project?* The phase 2 measurements stay on Compose; this cluster shows
  operability: self-healing, failover across servers, and every change through git.

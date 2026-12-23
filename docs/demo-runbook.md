# Demo runbook

A live hot sale on the 3-node k3s cluster: push a change through git, kill the database primary, then kill the
whole server it moved to, and prove no Seat was sold twice. About 10 minutes. Every expected number below
comes from a rehearsal on this cluster (dates in the table); none of them is a phase 2 measurement, which all
come from the Compose topology in sa-phase-02.

## The day before: presenting from the school's network

Every command runs on the home PC (`fedora`, Tailscale 100.116.31.106), over SSH from the presenting laptop: kubectl,
k9s, `demo.sh` and k6 stay on the home LAN exactly as rehearsed, and Tailscale carries only the SSH session and
the browser tabs (OpenWrt advertises 10.10.10.0/24, 10.10.20.0/24 and 10.10.30.0/24; port 80 of the nodes is open
to the tailnet). Check from a network that is not home, a phone hotspot, before the day:

1. `ssh ngochant@100.116.31.106`, then everything inside **tmux** (`tmux new -s demo`, later `tmux attach -t demo`):
   a dropped SSH session must not end `watch` or a command halfway. k6 runs in the background anyway.
2. In the laptop's browser: http://web.strycks.dpdns.org/api/v1/events (200), http://grafana.strycks.dpdns.org and
   http://argocd.strycks.dpdns.org. On a Linux laptop: `sudo tailscale set --accept-routes` first (macOS and
   phones accept subnet routes by default). If a name does not resolve, try http://10.10.30.131 to tell DNS
   from routing.
3. The home PC must stay on: suspend on AC is off (`gsettings get org.gnome.settings-daemon.plugins.power
   sleep-inactive-ac-type` prints `'nothing'`), and do not log out of it.
4. Keep the backup video on the presenting laptop itself, not streamed.

Fallback if SSH to the home PC is not possible: `scripts/load-vm.sh` creates a k6 load VM next to the cluster and
opens SSH and the Kubernetes API of the nodes to the tailnet; with `LOAD_FIP` set in homelab.env, `./demo.sh
sale` runs k6 there.

## Before the presentation (T-60 min)

1. VMs up (from `hl-server`, admin credentials sourced): `export OS_PROJECT_NAME=sa-phase-2; openstack server
   start k3s-1 k3s-2 k3s-3`. Give them 15 minutes on the HDD.
2. Health, from `~/Documents/sa-phase-02-deploy`, with `export KUBECONFIG=~/.kube/k3s-demo.yaml`:
   - `./demo.sh status`: 3 nodes Ready, every pod `1/1`, and which node holds the PostgreSQL primary.
   - `kubectl -n argocd get applications`: all 11 `Synced` and `Healthy`.
   - `kubectl -n argocd get imageupdater ticket`: `READY True`, and `./demo.sh pipeline` shows the same short SHA
     for main, Image Updater and the running sales pods.
   - `kubectl -n ticket get cluster ticket-db`: 3 ready instances. If one stays not ready, see below.
   - Prometheus still compacts: `prometheus_tsdb_compactions_failed_total` and `prometheus_tsdb_wal_writes_failed_total`
     are both 0 at http://prometheus.strycks.dpdns.org. If not, its memory disk is filling up and Grafana goes blank:
     `kubectl -n monitoring delete pod prometheus-monitoring-kube-prometheus-prometheus-0` starts it empty, good for
     about 5 hours.
3. The DNS name (Cloudflare, DNS only) points at 10.10.30.131: `curl http://<name>/api/v1/events` must answer
   200 from the LAN and from a Tailscale device.
4. Browser tabs, no port-forwards (they go through the gateway's virtual IP, so they survive a node kill too):
   - http://grafana.strycks.dpdns.org opens on the Failover dashboard. Add `?kiosk` to the URL for full screen.
   - http://argocd.strycks.dpdns.org, user `admin`,
     password: `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`.
   - Spare: http://prometheus.strycks.dpdns.org and http://jaeger.strycks.dpdns.org.
5. **Record a backup video** of one full run (the script below) with RUN 6, in case the live run goes wrong.
   Then bring the killed node back (After the demo) before the presentation.
6. A fresh Event for the live demo: `./demo.sh seed 7` (~25 s; the 1,000 buyers' accounts already exist, it
   only creates the Event and waits until catalogue lists it). Every RUN can be used once (its 5,000 Seats get
   sold); 1, 2, 3, 5, 11, 12 and 13 are spent. Seed only the Event; the buyers log in by themselves at step 2,
   because their tokens live 5 minutes. `demo.sh sale` runs sa-phase-02's k6 harness from a copy that lifts its cap of
   four hot-sale Events; the scenario is unchanged.

## The three demos, with evidence

`./demo.sh timeline` prints one timestamped line per change (nodes, virtual IP, primary, sales, a real request, Argo
CD), counts the seconds since the kill, ends with a summary and keeps everything in `results/timeline-*.log`. Keep it
running in its own terminal from the first demo to the last.

**Set the stage, at least 30 minutes before.** `./demo.sh stage` shows what runs on which node. Kill a node that holds
none of the tools (k3s-3 on 2026-12-23) and never k3s-1: kubectl talks to it. The story needs the virtual IP and the
PostgreSQL primary on that node:

1. `./demo.sh kill-pg-primary`, wait for 3 ready instances, `./demo.sh stage`; repeat until the primary is on it. Which
   standby wins is CloudNativePG's choice.
2. `./demo.sh move-vip 3` last (~20 s a move; clients see ~3 s of timeouts, 2026-12-23).

| # | Demo | Do | Show |
| --- | --- | --- | --- |
| A | GitOps | `./demo.sh scale-sales 3`, Argo CD open on `ticket`. Ctrl-C once it says synced | the timeline's `Argo CD: ticket Synced at commit ...`, the same commit on GitHub, the third pod |
| B | Hot sale and traces | `./demo.sh seed 7` beforehand; `./demo.sh sale 7 50`; a minute in, `./demo.sh traces` | a placed Order (201) and a refused one (409), each with its trace id: open the link in Jaeger |
| C | Node kill | ~70 s into the sale, `./demo.sh kill-node 3`; talk over the timeline | NotReady, virtual IP, promotion, first sales pod, then the summary |
| B again | A failed request | once sales is back, `./demo.sh traces` | an Order that got a 5xx: with no sales pod ready the trace ends at the gateway |
| End | Proof | about 2 minutes after the sale, `./demo.sh check 7` | 11 invariants, all 0 |

Jaeger keeps traces in memory and drops the oldest: run `traces` within a few minutes of the sale.

## Screen layout

| Where | What |
| --- | --- |
| Left half | Grafana, Failover dashboard (kiosk) |
| Right top | Terminal: `./demo.sh watch` (one line a second: nodes, primaries, ready pods, a live request) |
| Right bottom | Terminal for the commands |
| Browser tab | Argo CD, application `ticket` (the tree of Deployments and pods) |

## The script

k6 talks to the gateway's virtual IP (10.10.30.131), which kube-vip moves off a dead node, so any node can be
killed; kubectl talks to k3s-1, so after killing k3s-1 add `--server https://<another node>:6443`. Do the GitOps
step before the node kill: Argo CD runs one
application controller, and if it is on the killed node, syncing waits until the node is back.

| # | Do | Say | Expect |
| --- | --- | --- | --- |
| 0 | At the very start of the talk: merge a small, visible change to sa-phase-02 main (or have it merged), and leave `./demo.sh pipeline` running in a spare terminal | "I just merged a code change. I won't touch the cluster: watch it arrive by itself." | CI publishes in ~6.5 min, Image Updater commits within 1 min, Argo CD syncs within 3 min, then the rollout: allow 20 min from the merge (11 min from the commit to the last pod, 2026-12-23). It must be over before the sale |
| 1 | Show Argo CD's app tree | "Everything in this cluster comes from git. Three servers; every tier has a copy on another server: PostgreSQL 3 instances, Kafka 3 brokers, Redis under Sentinel, two of each service." | 11 apps Synced/Healthy |
| 2 | `./demo.sh sale 7 50` | "A hot sale: 5,000 Seats, 50 buyers arriving per second, through the Waiting Room." | ~20 s of logins, then Requests and Orders rise on Grafana. `./demo.sh sale-log 7` in a spare terminal follows k6 |
| 3 | `./demo.sh scale-sales 3` | "A change, the GitOps way: I don't touch the cluster, I push to git. Argo CD applies it." | "Argo CD synced it" ~10 s after the push; a 3rd sales pod in the Argo CD tree. Do not wait for it to be ready (minutes on this disk): go on |
| 4 | `./demo.sh kill-pg-primary` | "Now I kill the database primary." | prints the new primary after ~45 s; it is on another server |
| 5 | `./demo.sh status \| sed -n 5p`, then `./demo.sh kill-node N` with N the new primary's node | "And now I pull the power on that whole server. Not a container: the VM." | watch: `k3s-N:DOWN` after ~16 s; sales 0/2 while there is no primary; new primary at ~55-70 s; sales back at ~65-85 s. If N also holds the virtual IP (`kubectl -n ticket get svc gateway-vip -o jsonpath='{.metadata.annotations.kube-vip\.io/vipHost}'`), requests time out for ~20 s until it moves |
| 6 | Point at the watch and Grafana | "Kubernetes noticed in 16 seconds. CloudNativePG promoted a standby that already had every committed write, because one standby is synchronous." | 5xx spike, then back to 0 |
| 7 | About 2 minutes after the sale ended: `./demo.sh check 7` | "The question that matters: did we sell any Seat twice, lose a payment, or leave a charge un-voided?" | the 11 invariants, all `0` |
| 8 | Back to the `pipeline` terminal, then the Argo CD history of `ticket` | "The change I merged at the start: CI built and published it, Image Updater committed the new tag to the deploy repo, Argo CD rolled it out. Nobody ran kubectl or SSH." | one line per stage; the last shows the new SHA on both sales pods |
| 9 | Close | The honest limits (below) | |

## After the demo

```sh
./demo.sh scale-sales 2
./demo.sh start-node N         # N: the node you killed
./demo.sh rejoin-node N        # once it answers SSH (~1.5 min); back Ready ~3 min after start-node
kubectl -n ticket get cluster ticket-db
```

If the cluster shows 2 ready instances for more than ~5 minutes after the rejoin, the killed primary holds a
few bytes of WAL no standby received and waits for them forever ("not yet accepting connections"): rebuild it
from the primary with `./demo.sh reclone-pg N` (~2.5 min). It happened after one of three node kills.

## Expected numbers (rehearsals)

| Rehearsal | Result |
| --- | --- |
| Node holding both the virtual IP and the primary hard-killed, RUN 12 (2026-12-23), 50 arrivals/s, k6 through the virtual IP | NotReady at ~10 s; the virtual IP answered from k3s-3 at 23 s (none of its probes answered in between); new primary at 56 s; `GET /events` back to 200 at 65 s (502 from the gateway in between: no service ready without a primary); 6.45% of 102,595 requests failed, 73 buyers paid; **0 invariant violations**. k3s-2 rejoined with no replica rebuild. |
| Full demo, RUN 3 (2026-12-16): GitOps change, primary pod killed, then its new node hard-killed, in one 3-minute sale | Argo CD applied the push in 10 s; pod kill: new primary in 47 s; node kill: NotReady at 16 s, failover decided at 36 s, promoted at 72 s, sales serving at 83 s; 2.04% of 113,243 requests failed, 48 buyers paid; **0 invariant violations** |
| Node `k3s-2` hard-killed mid-sale, holding the primary (2026-12-16, before the second operator) | 0.39% of 130,534 requests failed; 0 invariant violations |
| PostgreSQL primary pod killed mid-sale (2026-12-15, Kafka and Redis single) | new primary after 38 s; 0.98% of 119,182 requests failed; 0 violations; 142 Orders Paid in the database, 140 seen as paid by k6 (2 replies lost in the failover, no Order lost) |
| Rolling deploy of sales under a 10/s book load (2026-12-16, `./demo.sh rollout-test`) | 216 s; 6.5% failed in the window, nearly all database commits past sales' 3 s socket timeout while the new JVMs loaded the disk; 10 of 149 were 502s. Not zero-downtime on this disk: do not claim it |
| Rejoin of a killed node | etcd member replaced and promoted to voter within 40 s of k3s starting |

## If something goes wrong

| Symptom | Do |
| --- | --- |
| `watch` prints "Kubernetes API unreachable" for a few seconds after the kill | Expected: etcd is electing a leader. Keep talking; it comes back. |
| sales stays 0/2 for more than ~2 min after the node kill | `kubectl -n ticket get cluster ticket-db` and `kubectl -n cnpg-system get pods -o wide`: one operator must run on a surviving node. |
| `scale-sales` hangs at "waiting for Argo CD" | Argo CD's controller is on a dead node: Ctrl-C, carry on, it applies once the node is back. |
| k6 output stops or errors | It runs in the background; switch to the backup video for the rest, then run `./demo.sh check 7` live anyway. |
| A pod stuck `Terminating` on the dead node | Normal until the node is back; the system already serves from the others. |
| Grafana or Argo CD tab errors (502) | The tool's own pod is restarting or on the dead node; the API is unaffected. Reload in a minute. |
| Argo CD shows `ticket` Progressing, "Caused by Service:ticket/gateway-vip" | Should no longer happen: Argo CD counts the Service Healthy once kube-vip announces it (`argocd/values.yaml`). If it does, check `kubectl -n ticket get svc gateway-vip -o yaml` for the `kube-vip.io/vipHost` annotation; traffic is what matters: `curl http://10.10.30.131/api/v1/events`. |

## The honest limits (say them before someone asks)

- **Every push to sa-phase-02 main rolls all five services**, docs included: CI publishes a new tag for each
  commit. Merge nothing there during the sale except the one change of step 0, and merge that before the sale:
  a rolling deploy under load failed 6.5% of requests on this disk.

- **One physical server.** The 3 VMs share one DL380 and one RAID1 of HDDs: this survives the loss of a
  server, not of the machine.
- **The disk.** fdatasync p99 is 388 ms (fio, 2026-12-15), so failover takes ~70 s, pods start slowly and
  only ~50-140 buyers pay in 3 minutes. The point of the demo is the 0 violations, not the speed.
- **Settings sized for that disk**, all in this repository with the incident that set them: etcd with
  `unsafe-no-fsync` (demo-only; a hard-killed node rejoins with a fresh etcd member), longer KRaft and leader
  election timeouts, the journal, Prometheus and Grafana in memory.
- **No WAL archive**, so no planned switchover: one stalled waiting for WAL only the old primary had.
- **The entry address.** One virtual IP (kube-vip) moves between the three gateways; after a power-off it moves
  once the dead holder's 20 s lease runs out: 23 s measured (2026-12-23), so clients see ~20 s of timeouts
  before the first answer from another node. A planned move (its pod deleted) failed none of 271 probes.

## Likely questions

- *Why does sales go 0/2 when only one server died?* Its readiness includes the database (fail fast): with
  no primary, both instances report not ready and the gateway answers 503 at once instead of hanging.
- *Could a write acknowledged before the kill be lost?* Not while a standby is up: one standby is
  synchronous (`ANY 1`), so a commit returns only once a second server has it, and CloudNativePG promotes
  the most advanced standby. With no standby left, the primary keeps writing (not strict), as in ADR 0007.
- *Why 70 seconds?* 16 s to call the node dead, ~20 s for CloudNativePG to decide, ~25 s for the standby
  to stop replicating and start promoting, 11 s to promote on this disk.
- *How does code get into the cluster?* sa-phase-02's CI publishes each main commit's images to GHCR, tagged
  with the full commit SHA. Argo CD Image Updater (in the cluster) sees the newer build and commits the tag
  to this repo's `overlays/demo/kustomization.yaml` with its own write deploy key; Argo CD syncs that commit.
  The app repo knows nothing about the cluster, and every running version is a commit here. To roll back code,
  revert it in sa-phase-02, so CI publishes a new build: reverting the tag here does not last, because Image Updater
  commits the newest build again. For settings, `git revert` here is the rollback.
- *Where are the passwords and keys?* In git, encrypted: `secrets/` holds SealedSecrets that only the Sealed
  Secrets controller's private key can open. The key itself is backed up off the cluster
  (`scripts/sealing-key.sh`). The one Secret outside git is Argo CD's read key for this repo, since Argo CD
  needs it before it can read anything.
- *Why Kubernetes for a course project?* The phase 2 measurements stay on Compose; this cluster shows
  operability: self-healing, failover across servers, every change through git.

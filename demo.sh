#!/usr/bin/env bash
# The live demo: a hot sale on the k3s cluster, faults injected while it runs, then the integrity check.
# Uses sa-phase-02's own load-test harness (seed_v2.py, k6/hot-sale.js, sql/invariants-v2.sql).
#
#   ./demo.sh seed [RUN]            Customers and Admin (once), and the Gated Event "Loadtest Hot Sale RUN"
#   ./demo.sh sale [RUN] [RATE]     log in 1,000 buyers, then the hot sale at RATE arrivals/s (default 50),
#                                   in the background, on the load VM when LOAD_FIP is set (see below)
#   ./demo.sh sale-log [RUN]        follow the sale's k6 output; at its end it copies the results to results/
#   ./demo.sh kill-pg-primary       SIGKILL the PostgreSQL primary pod; CloudNativePG promotes a standby
#   ./demo.sh kill-sales            SIGKILL one sales pod; the gateway routes to the other
#   ./demo.sh kill-node N           hard power-off of VM k3s-N (virsh destroy on the Nova host)
#   ./demo.sh start-node N          power it back on; then ./demo.sh rejoin-node N (see there)
#   ./demo.sh rejoin-node N         wipe k3s-N's etcd member and join it fresh (needed after a hard kill:
#                                   etcd runs with unsafe-no-fsync, so the killed member may have lost its tail)
#   ./demo.sh reclone-pg N          rebuild replica ticket-db-N from the primary, if it stays not ready after a rejoin
#   ./demo.sh check [RUN]           data-integrity invariants over the Event (0 violations = pass)
#   ./demo.sh rollout-test [RATE]   measure a rolling deploy of sales under a steady book load (default 10/s)
#   ./demo.sh scale-sales N         commit and push sales' replica count; Argo CD rolls it out (GitOps)
#   ./demo.sh pipeline              follow a code change: sa-phase-02 main -> CI -> GHCR -> Image Updater -> rollout
#   ./demo.sh watch                 one status line a second: nodes, primaries, ready pods, a live request
#   ./demo.sh timeline              record every change with its time: nodes, virtual IP, primary, sales, Argo CD; seconds
#                                   since the kill and a summary after kill-node; kept in results/timeline-*.log
#   ./demo.sh traces [SINCE]        trace ids of a placed, a refused and a failed order, from the gateways' logs (default 5m)
#   ./demo.sh stage                 what runs on which node, and which node is safe to kill
#   ./demo.sh move-vip N            move the virtual IP to k3s-N (its holder's kube-vip pod restarts until it lands there)
#   ./demo.sh status                nodes, PostgreSQL primary, pods
#
# With LOAD_FIP set (homelab.env), k6 runs on the load VM k6-load next to the cluster, as sa-phase-02's measured
# runs did, and reaches the virtual IP inside k3s-net: only commands cross the laptop's link. Needed when the
# laptop is on Tailscale (the school): ~465 requests/s over the internet would measure the link, not the cluster.
# k6 reaches the gateway on its virtual IP (VIP_FIP in homelab.env), which moves off a dead node. kubectl still
# talks to k3s-1: after killing k3s-1, use kubectl --server https://<another node's IP>:6443.
set -euo pipefail
cd "$(dirname "$0")"
source homelab.env
export KUBECONFIG=${KUBECONFIG:-$HOME/.kube/k3s-demo.yaml}
APP=${APP:-../sa-phase-02}
# the gateway's virtual IP (lb/kube-vip.yaml) when there is one: it survives the loss of any node
BASE_URL=${BASE_URL:-http://${VIP_FIP:-$FIP_1}}
NOVA_HOST=${NOVA_HOST:-hl-server}
K="kubectl -n ticket"
mkdir -p results

primary() { $K get cluster ticket-db -o jsonpath='{.status.currentPrimary}'; }
psql_primary() { $K exec -i "$(primary)" -c postgres -- psql -U postgres -d ticket -v ON_ERROR_STOP=1 -q "$@"; }
stamp() { date +%H:%M:%S; }
fip() { local v="FIP_$1"; echo "${!v}"; }
openstack_on_host() {
  ssh "$NOVA_HOST" "source ~/kolla-venv/bin/activate && source /etc/kolla/admin-openrc.sh && export OS_PROJECT_NAME=$PROJECT && $1"
}

cmd=${1:-status}; shift || true
case "$cmd" in
seed)
  RUN=${1:-1}
  have=$(psql_primary -tA -c "SELECT count(*) FROM identity.customers WHERE email LIKE 'loadtest-%'")
  python3 - "$APP/loadtest" "$BASE_URL" "$RUN" "$have" <<'PY'
import subprocess, sys, time, urllib.parse
sys.path.insert(0, sys.argv[1])
import seed_v2
base, run, have = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
def psql(sql):
    subprocess.run(["bash", "-c", 'kubectl -n ticket exec -i "$(kubectl -n ticket get cluster ticket-db '
                    '-o jsonpath={.status.currentPrimary})" -c postgres -- psql -U postgres -d ticket -v ON_ERROR_STOP=1 -q'],
                   input=sql, text=True, check=True)
if have == 0:
    print(f"seeding {seed_v2.CUSTOMERS} Customers and the Admin")
    psql(seed_v2.CUSTOMERS_SQL)
else:
    print(f"{have} Customers already there")
token = seed_v2.login(base, seed_v2.ADMIN)
name = f"Loadtest Hot Sale {run}"
event_id = seed_v2.create(base, token, (name, 5000, 4, 1, True))
print(f"{name}: Event {event_id}, waiting for catalogue to list it")
for _ in range(300):
    page = seed_v2.request("GET", f"{base}/api/v1/events?search={urllib.parse.quote(name)}&size=5", timeout=10)
    if any(e["name"] == name for e in page["content"]):
        print("catalogue lists it: ready for ./demo.sh sale", run); break
    time.sleep(2)
else:
    sys.exit("catalogue did not list the Event in 10 minutes")
PY
  ;;
sale)
  RUN=${1:-1}; RATE=${2:-50}
  tokens=results/tokens-$RUN.json
  mkdir -p "results/sale-$RUN"
  # sa-phase-02's harness names four hot-sale Events and stops at RUN 4; a demo needs more fresh ones. Run it
  # from a copy with only that cap raised, so the app repository and the scenario stay as they are.
  k6dir=results/.k6
  rm -rf "$k6dir" && cp -r "$APP/loadtest/k6" "$k6dir"
  sed -i 's/^export const HOT_SALE_EVENTS = 4;$/export const HOT_SALE_EVENTS = 99;/' "$k6dir/lib/seed.js"
  grep -q '^export const HOT_SALE_EVENTS = 99;$' "$k6dir/lib/seed.js" \
    || { echo "sale: lib/seed.js no longer has HOT_SALE_EVENTS = 4; update demo.sh" >&2; exit 1; }
  if [[ -n ${LOAD_FIP:-} ]]; then
    # the same two k6 steps on the load VM, against the virtual IP inside k3s-net
    ssh "$SSH_USER@$LOAD_FIP" "rm -rf demo/k6 && mkdir -p demo/sale-$RUN"
    scp -q -r "$k6dir" "$SSH_USER@$LOAD_FIP:demo/k6"
    ssh "$SSH_USER@$LOAD_FIP" "cd demo && k6 run -q -e API=v2 -e BASE_URL=http://$VIP -e COUNT=1000 -e FIRST=4001 \
      -e TOKENS_FILE=\$PWD/tokens-$RUN.json k6/tokens.js"
    echo "$(stamp) hot sale $RUN at $RATE arrivals/s for up to 3 minutes, on k6-load; follow: ./demo.sh sale-log $RUN"
    ssh "$SSH_USER@$LOAD_FIP" "cd demo && nohup k6 run -e API=v2 -e BASE_URL=http://$VIP -e RATE=$RATE -e RUN=$RUN \
      -e WAITING_ROOM=1 -e DURATION=3m -e TOKENS_FILE=\$PWD/tokens-$RUN.json -e RESULTS_DIR=\$PWD/sale-$RUN \
      k6/hot-sale.js >sale-$RUN.log 2>&1 </dev/null &"
  else
    # access tokens live 5 minutes (ADR 0006): take them right before the sale, and keep the sale under that
    k6 run -q -e API=v2 -e BASE_URL="$BASE_URL" -e COUNT=1000 -e FIRST=4001 -e TOKENS_FILE="$PWD/$tokens" \
      "$k6dir/tokens.js"
    echo "$(stamp) hot sale $RUN at $RATE arrivals/s for up to 3 minutes; follow: ./demo.sh sale-log $RUN"
    nohup k6 run -e API=v2 -e BASE_URL="$BASE_URL" -e RATE="$RATE" -e RUN="$RUN" -e WAITING_ROOM=1 \
      -e DURATION=3m -e TOKENS_FILE="$PWD/$tokens" -e RESULTS_DIR="$PWD/results/sale-$RUN" \
      "$k6dir/hot-sale.js" >"results/sale-$RUN.log" 2>&1 &
  fi
  ;;
sale-log)
  RUN=${1:-1}
  if [[ -n ${LOAD_FIP:-} ]]; then
    # follows until k6 exits, then copies its log and results here (Ctrl-C stops following, not the sale)
    # [k]6: the pattern must not match this remote shell's own command line
    ssh "$SSH_USER@$LOAD_FIP" "cd demo && pid=\$(pgrep -f '[k]6 run .*-e RUN=$RUN ' | head -n1);
      if [ -n \"\$pid\" ]; then tail --pid=\$pid -n +1 -f sale-$RUN.log; else cat sale-$RUN.log; fi" || true
    scp -q -r "$SSH_USER@$LOAD_FIP:demo/sale-$RUN.log" "$SSH_USER@$LOAD_FIP:demo/sale-$RUN" results/ \
      && echo "$(stamp) copied to results/sale-$RUN.log and results/sale-$RUN/"
  else
    tail -n +1 -f "results/sale-$RUN.log"
  fi
  ;;
kill-pg-primary)
  p=$(primary)
  echo "$(date +%s.%N) PostgreSQL primary $p killed" >results/.mark
  echo "$(stamp) killing PostgreSQL primary $p on $($K get pod "$p" -o jsonpath='{.spec.nodeName}')"
  $K delete pod "$p" --grace-period=0 --force 2>/dev/null
  until [[ "$(primary)" != "$p" ]]; do sleep 1; done
  echo "$(stamp) new primary: $(primary)"
  ;;
kill-sales)
  p=$($K get pods -l app=sales -o jsonpath='{.items[0].metadata.name}')
  echo "$(stamp) killing $p"
  $K delete pod "$p" --grace-period=0 --force 2>/dev/null
  ;;
kill-node|start-node)
  n=${1:?node number 1-3}
  inst=$(openstack_on_host "openstack server show k3s-$n -f value -c OS-EXT-SRV-ATTR:instance_name")
  if [[ $cmd == kill-node ]]; then
    echo "$(stamp) powering off k3s-$n ($inst) the hard way"
    echo "$(date +%s.%N) k3s-$n powered off" >results/.mark
    ssh "$NOVA_HOST" "sudo docker exec nova_libvirt virsh destroy $inst"
  else
    # a hard reboot works whether Nova has noticed the power-off yet (ACTIVE) or not (SHUTOFF)
    openstack_on_host "openstack server reboot --hard k3s-$n"
    echo "$(stamp) k3s-$n starting; after a hard kill run: ./demo.sh rejoin-node $n"
  fi
  ;;
rejoin-node)
  n=${1:?node number 1-3}
  # with an empty data dir, k3s-1's cluster-init would found a new cluster: join through k3s-2 instead
  ssh "$SSH_USER@$(fip "$n")" "sudo systemctl stop k3s; sudo rm -rf /var/lib/rancher/k3s/server/db; \
    sudo sed -i 's#^cluster-init: true#server: \"https://$K3S_2_IP:6443\"#' /etc/rancher/k3s/config.yaml"
  kubectl delete node "k3s-$n" --wait=true   # k3s removes the node's etcd member with it
  ssh "$SSH_USER@$(fip "$n")" 'sudo systemctl start k3s'
  echo "$(stamp) k3s-$n rejoining with an empty etcd member"
  ;;
reclone-pg)
  # A primary killed with its node may hold a few bytes of WAL no standby got; once it comes back as a
  # replica it waits for them forever ("not yet accepting connections"). Rebuild it from the primary:
  # its volume and pod go, and CloudNativePG clones a fresh instance. Every committed write is on the others.
  n=${1:?instance number 1-3}
  [[ "$(primary)" != "ticket-db-$n" ]] || { echo "ticket-db-$n is the primary: refusing" >&2; exit 1; }
  echo "$(stamp) rebuilding ticket-db-$n from $(primary)"
  $K delete pvc "ticket-db-$n" --wait=false
  $K delete pod "ticket-db-$n"
  until [[ "$($K get cluster ticket-db -o jsonpath='{.status.readyInstances}')" == 3 ]]; do sleep 5; done
  echo "$(stamp) 3 instances ready: $($K get pods -l cnpg.io/cluster=ticket-db -o name | tr '\n' ' ')"
  ;;
check)
  RUN=${1:-1}
  psql_primary -v events="Loadtest Hot Sale $RUN" <"$APP/loadtest/sql/invariants-v2.sql"
  ;;
rollout-test)
  # Zero-downtime deploy, measured the way sa-phase-02 measures its faults (loadtest/faults.sh): a steady book
  # load (k6/fault.js) on a fresh Event, a rolling deploy of sales pushed through git in the middle, then
  # fault_report.py over the deploy window: requests, failed share (no response or 5xx), recovery.
  # sized so the Event stays near the hot sale's 5,000 Seats: creating ~16,000 at once outlasts sales' 3 s
  # database socket timeout on the HDD (HTTP 500)
  RATE=${1:-10}; WARMUP=30; COOLDOWN=30; MAX_ROLLOUT=${MAX_ROLLOUT:-420}
  out=results/rollout-$(date +%Y%m%d-%H%M%S); mkdir -p "$out"
  hash='$2a$10$HxPCwAysCl/cAKxpANoI2uw2Re2f4s8cSN4ZDMkOkP.EVhE1FO6yi'   # loadtest-password
  psql_primary <<SQL
INSERT INTO identity.customers (email, password_hash, full_name)
SELECT 'loadtest-' || g || '@loadtest.local', '$hash', 'Loadtest Customer ' || g
FROM generate_series(20001, 20300) AS g ON CONFLICT (email) DO NOTHING;
INSERT INTO identity.customers (email, password_hash, full_name, role)
VALUES ('loadtest-fault-admin@loadtest.local', '$hash', 'Loadtest Fault Admin', 'ADMIN') ON CONFLICT (email) DO NOTHING;
SQL
  admin=$(curl -fsS -X POST "$BASE_URL/api/v1/auth/login" -H 'Content-Type: application/json' \
    -d '{"email":"loadtest-fault-admin@loadtest.local","password":"loadtest-password"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["accessToken"])')
  seats=$((RATE * (WARMUP + MAX_ROLLOUT + COOLDOWN) * 12 / 10 + 100))
  name="Loadtest Rollout $(date -u +%Y%m%dT%H%M%SZ)"
  event=$(curl -fsS -X POST "$BASE_URL/api/v1/admin/events" -H "Authorization: Bearer $admin" -H 'Content-Type: application/json' \
    -d "{\"name\":\"$name\",\"venue\":\"Rollout Hall\",\"totalSeats\":$seats,\"maxSeatsPerUser\":$seats,\"holdDurationMinutes\":1,
         \"startsAt\":\"$(date -u -d '+1 day' +%FT%TZ)\",\"endsAt\":\"$(date -u -d '+2 days' +%FT%TZ)\"}" \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
  curl -fsS -X PATCH "$BASE_URL/api/v1/admin/events/$event" -H "Authorization: Bearer $admin" \
    -H 'Content-Type: application/json' -d '{"status":"ON_SALE"}' >/dev/null
  IFS='|' read -r first last count < <(psql_primary -tA -c "SELECT min(id), max(id), count(*) FROM sales.seats WHERE event_id = $event")
  echo "$(stamp) Event $event ($count Seats); book load at $RATE/s; results in $out"
  K6_CSV_TIME_FORMAT=unix_milli k6 run --quiet -e API=v2 -e BASE_URL="$BASE_URL" -e EVENT_ID="$event" \
    -e FIRST_SEAT="$first" -e SEATS="$count" -e FIRST_CUSTOMER=20001 -e CUSTOMERS=300 -e RATE="$RATE" \
    -e DURATION="$((WARMUP + MAX_ROLLOUT + COOLDOWN))s" --out "csv=$out/requests.csv" \
    "$APP/loadtest/k6/fault.js" >"$out/k6.log" 2>&1 &
  k6=$!
  trap 'kill $k6 2>/dev/null || true' EXIT
  until grep -q 'phase=load' "$out/requests.csv" 2>/dev/null; do sleep 0.5; done
  sleep "$WARMUP"
  git pull -q --rebase --autostash   # as in scale-sales
  start=$(date +%s.%N)
  n=$(( $(sed -n 's/.*demo\/rollout: "\([0-9]*\)".*/\1/p' overlays/demo/kustomization.yaml) + 1 ))
  sed -i "s/demo\/rollout: \"[0-9]*\"/demo\/rollout: \"$n\"/" overlays/demo/kustomization.yaml
  git commit -qm "demo: roll sales out (rollout test $n)" overlays/demo/kustomization.yaml && git push -q
  kubectl -n argocd annotate application ticket argocd.argoproj.io/refresh=normal --overwrite >/dev/null
  echo "$(stamp) pushed rollout $n; waiting for Argo CD and the rollout"
  until [[ "$($K get deploy sales -o jsonpath='{.spec.template.metadata.annotations.demo/rollout}')" == "$n" ]]; do sleep 1; done
  $K rollout status deploy/sales --timeout="${MAX_ROLLOUT}s" >/dev/null
  end=$(date +%s.%N)
  echo "$(stamp) rollout done in $(awk "BEGIN{printf \"%.0f\", $end - $start}") s; $COOLDOWN s of cooldown"
  sleep "$COOLDOWN"; kill $k6 2>/dev/null || true; wait $k6 2>/dev/null || true
  python3 "$APP/loadtest/fault_report.py" --csv "$out/requests.csv" --fault rolling-deploy \
    --start "$start" --end "$end" --out "$out/report.json"
  ;;
scale-sales)
  # the GitOps moment: the change goes to git, and Argo CD, not kubectl, puts it in the cluster
  n=${1:?replica count}
  git pull -q --rebase --autostash   # Image Updater commits to this branch too: without this the push is rejected
  sed -i "s/  - {name: sales, count: [0-9]*}/  - {name: sales, count: $n}/" overlays/demo/kustomization.yaml
  git commit -qm "demo: run $n sales instances" overlays/demo/kustomization.yaml
  git push -q
  echo "$(stamp) pushed $(git rev-parse --short HEAD): sales to $n; asking Argo CD to look now instead of in 3 min"
  kubectl -n argocd annotate application ticket argocd.argoproj.io/refresh=normal --overwrite >/dev/null
  until [[ "$($K get deploy sales -o jsonpath='{.spec.replicas}')" == "$n" ]]; do sleep 1; done
  echo "$(stamp) Argo CD synced it; waiting for the pods"
  $K rollout status deploy/sales --timeout=600s
  ;;
pipeline)
  # the code path, one line per change: a commit on sa-phase-02 main -> CI publishes its images to GHCR ->
  # Image Updater commits the new tag here -> Argo CD rolls it out. Ctrl-C to stop.
  set +e
  last=""
  while true; do
    head=$(gh api repos/14m6d4/sa-phase-02/commits/main --jq '.sha[0:7] + " " + (.commit.message | split("\n")[0])' 2>/dev/null)
    sha=${head%% *}
    ci=$(gh api "repos/14m6d4/sa-phase-02/actions/runs?branch=main&event=push&per_page=10" \
      --jq "[.workflow_runs[] | select(.name == \"CI\" and (.head_sha | startswith(\"$sha\")))][0] | .status + \" \" + (.conclusion // \"\")" 2>/dev/null)
    bump=$(gh api "repos/strycks/sa-phase-02-deploy/commits?sha=$(git rev-parse --abbrev-ref HEAD)&path=overlays/demo/kustomization.yaml&per_page=20" \
      --jq '[.[] | select(.commit.author.name == "argocd-image-updater")][0].commit.message // ""' 2>/dev/null \
      | grep -o -- '-> [0-9a-f]\{7\}' | tail -1 | cut -c4-)
    running=$($K get pods -l app=sales -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.spec.containers[0].image}{"\n"}{end}' 2>/dev/null \
      | sed 's/.*://' | cut -c1-7 | sort | uniq -c | awk '{printf "%s x%s ", $2, $1}')
    now="main ${head:-?} | CI ${ci:-not started} | Image Updater ${bump:-no bump yet} | sales ready: ${running:-none}"
    [[ "$now" != "$last" ]] && echo "$(stamp) $now" && last=$now
    sleep 10
  done
  ;;
watch)
  # one line a second, for the projector and as the fault's timeline (tee it to a file to keep it);
  # a failing probe or an API stall must not end it
  set +e
  while true; do
    probe=$(curl -s -o /dev/null -m 2 -w '%{http_code} %{time_total}' "$BASE_URL/api/v1/events" || true)
    redis=""
    for i in 0 1 2; do
      redis=$(timeout 2 $K exec "redis-sentinel-$i" -- redis-cli -p 26379 sentinel get-master-addr-by-name ticket \
        2>/dev/null | head -n1 | cut -d. -f1) && [[ -n $redis ]] && break
    done
    { kubectl get nodes -o json --request-timeout=3s; $K get pods,clusters.postgresql.cnpg.io -o json --request-timeout=3s; } \
      2>/dev/null | python3 scripts/watch.py "$probe" "$redis"
    sleep 1
  done
  ;;
timeline)
  exec python3 scripts/timeline.py "$BASE_URL" "results/timeline-$(date +%Y%m%d-%H%M%S).log" results/.mark \
    "$FIP_1" "$FIP_2" "$FIP_3"
  ;;
traces)
  # each gateway's log on its own, with a limit: the log of a pod on a dead node never answers
  for p in $($K get pods -l app=gateway -o name); do
    timeout 20 $K logs "$p" --since="${1:-5m}" 2>/dev/null || true
  done | python3 scripts/traces.py "${JAEGER_URL:-http://jaeger.strycks.dpdns.org}"
  ;;
stage)
  kubectl get pods -A -o json | python3 -c '
import json, sys
holder, primary = sys.argv[1:3]
tools = {"grafana": "Grafana", "prometheus": "Prometheus", "jaeger": "Jaeger",
         "argocd-application-controller": "Argo CD controller", "argocd-server": "Argo CD UI"}
on = {f"k3s-{n}": [] for n in (1, 2, 3)}
kept = {f"k3s-{n}": [] for n in (1, 2, 3)}
for p in json.load(sys.stdin)["items"]:
    labels, node = p["metadata"].get("labels", {}), p["spec"].get("nodeName")
    if node not in on or p["metadata"].get("deletionTimestamp"):
        continue
    name = labels.get("app.kubernetes.io/name") or labels.get("app")
    if name in tools:
        kept[node].append(tools[name])
    if p["metadata"]["name"] == primary:
        on[node].append("PostgreSQL primary")
    if labels.get("app") == "sales":
        on[node].append("sales")
on.setdefault(holder, []).insert(0, "virtual IP")
kept["k3s-1"].append("kubectl talks to it")
for n in on:
    print(f"{n}: {chr(44).join(on[n]) or chr(45)}\n       keep alive for: {(chr(44) + chr(32)).join(kept[n]) or chr(45)}")
best = min(("k3s-2", "k3s-3"), key=lambda n: len(kept[n]))
print(f"Best node to kill: {best}. The full story needs the virtual IP and the PostgreSQL primary on it.")
' "$(kubectl -n kube-system get lease plndr-svcs-lock -o jsonpath='{.spec.holderIdentity}')" "$(primary)"
  ;;
move-vip)
  n=k3s-${1:?node number 1-3}
  holder() { kubectl -n kube-system get lease plndr-svcs-lock -o jsonpath='{.spec.holderIdentity}'; }
  for _ in 1 2 3 4 5 6 7 8; do
    h=$(holder)
    [[ "$h" == "$n" ]] && { echo "$(stamp) virtual IP on $n"; exit 0; }
    echo "$(stamp) virtual IP on ${h:-nobody}, restarting its kube-vip"
    [[ -n "$h" ]] && kubectl -n kube-system delete pod --field-selector "spec.nodeName=$h" -l "$(kubectl -n kube-system get ds kube-vip -o json \
      | python3 -c 'import json,sys;print(",".join(f"{k}={v}" for k,v in json.load(sys.stdin)["spec"]["selector"]["matchLabels"].items()))')" >/dev/null
    for _ in $(seq 30); do [[ "$(holder)" != "$h" && -n "$(holder)" ]] && break; sleep 1; done
    kubectl -n kube-system rollout status ds/kube-vip --timeout=90s >/dev/null
  done
  echo "$(stamp) virtual IP is still on $(holder): run it again" >&2; exit 1
  ;;
status)
  kubectl get nodes
  p=$(primary)
  echo "PostgreSQL primary: $p on $($K get pod "$p" -o jsonpath='{.spec.nodeName}')"
  # No planned switchover here: without a WAL archive, CloudNativePG held a switchover's promotion back
  # waiting for WAL only the old primary had (2026-12-16). kill-pg-primary moves the primary instead.
  $K get pods -o wide
  ;;
*) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 1 ;;
esac

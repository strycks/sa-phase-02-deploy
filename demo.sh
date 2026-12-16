#!/usr/bin/env bash
# The live demo: a hot sale on the k3s cluster, faults injected while it runs, then the integrity check.
# Uses sa-phase-02's own load-test harness (seed_v2.py, k6/hot-sale.js, sql/invariants-v2.sql).
#
#   ./demo.sh seed [RUN]            Customers and Admin (once), and the Gated Event "Loadtest Hot Sale RUN"
#   ./demo.sh sale [RUN] [RATE]     log in 1,000 buyers, then the hot sale at RATE arrivals/s (default 50),
#                                   in the background; follow it with: tail -f results/sale-RUN.log
#   ./demo.sh kill-pg-primary       SIGKILL the PostgreSQL primary pod; CloudNativePG promotes a standby
#   ./demo.sh kill-sales            SIGKILL one sales pod; the gateway routes to the other
#   ./demo.sh kill-node N           hard power-off of VM k3s-N (virsh destroy on the Nova host)
#   ./demo.sh start-node N          power it back on; then ./demo.sh rejoin-node N (see there)
#   ./demo.sh rejoin-node N         wipe k3s-N's etcd member and join it fresh (needed after a hard kill:
#                                   etcd runs with unsafe-no-fsync, so the killed member may have lost its tail)
#   ./demo.sh check [RUN]           data-integrity invariants over the Event (0 violations = pass)
#   ./demo.sh scale-sales N         commit and push sales' replica count; Argo CD rolls it out (GitOps)
#   ./demo.sh watch                 one status line a second: nodes, primaries, ready pods, a live request
#   ./demo.sh status                nodes, PostgreSQL primary, pods
#
# k6 reaches the gateway on k3s-1 (BASE_URL): kill k3s-2 or k3s-3 during a sale, or set BASE_URL to another node.
set -euo pipefail
cd "$(dirname "$0")"
source homelab.env
export KUBECONFIG=${KUBECONFIG:-$HOME/.kube/k3s-demo.yaml}
APP=${APP:-../sa-phase-02}
BASE_URL=${BASE_URL:-http://$FIP_1}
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
  # access tokens live 5 minutes (ADR 0006): take them right before the sale, and keep the sale under that
  k6 run -q -e API=v2 -e BASE_URL="$BASE_URL" -e COUNT=1000 -e FIRST=4001 -e TOKENS_FILE="$PWD/$tokens" \
    "$APP/loadtest/k6/tokens.js"
  echo "$(stamp) hot sale $RUN at $RATE arrivals/s for up to 3 minutes; log: results/sale-$RUN.log"
  nohup k6 run -e API=v2 -e BASE_URL="$BASE_URL" -e RATE="$RATE" -e RUN="$RUN" -e WAITING_ROOM=1 \
    -e DURATION=3m -e TOKENS_FILE="$PWD/$tokens" -e RESULTS_DIR="$PWD/results/sale-$RUN" \
    "$APP/loadtest/k6/hot-sale.js" >"results/sale-$RUN.log" 2>&1 &
  ;;
kill-pg-primary)
  p=$(primary)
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
check)
  RUN=${1:-1}
  psql_primary -v events="Loadtest Hot Sale $RUN" <"$APP/loadtest/sql/invariants-v2.sql"
  ;;
scale-sales)
  # the GitOps moment: the change goes to git, and Argo CD, not kubectl, puts it in the cluster
  n=${1:?replica count}
  sed -i "s/  - {name: sales, count: [0-9]*}/  - {name: sales, count: $n}/" overlays/demo/kustomization.yaml
  git commit -qm "demo: run $n sales instances" overlays/demo/kustomization.yaml
  git push -q
  echo "$(stamp) pushed $(git rev-parse --short HEAD): sales to $n; asking Argo CD to look now instead of in 3 min"
  kubectl -n argocd annotate application ticket argocd.argoproj.io/refresh=normal --overwrite >/dev/null
  until [[ "$($K get deploy sales -o jsonpath='{.spec.replicas}')" == "$n" ]]; do sleep 1; done
  echo "$(stamp) Argo CD synced it; waiting for the pods"
  $K rollout status deploy/sales --timeout=600s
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
status)
  kubectl get nodes
  echo "PostgreSQL primary: $(primary)"
  $K get pods -o wide
  ;;
*) sed -n '2,20p' "$0"; exit 1 ;;
esac

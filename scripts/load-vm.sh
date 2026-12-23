#!/usr/bin/env bash
# The k6 load VM k6-load: 4 vCPU, 4 GB, on k3s-net next to the nodes, so a hot sale's requests reach the gateway's
# virtual IP inside the homelab instead of crossing the laptop's link (Tailscale at school). Like the load VM of
# sa-phase-02's measured runs. Idempotent: an existing flavor, VM or floating IP is kept.
#
#   scripts/load-vm.sh     then ./demo.sh sale runs k6 there (LOAD_FIP in homelab.env)
#
# Also lets the tailnet reach SSH and the Kubernetes API of every node (k3s-sg), as port 80 already does: over
# Tailscale, traffic arrives from the OpenWrt subnet router, not from the home LAN the original rules allow.
set -euo pipefail
cd "$(dirname "$0")/.."
source homelab.env
K6_VERSION=${K6_VERSION:-v2.4.0}   # the laptop's, so both run the same harness the same way
NOVA_HOST=${NOVA_HOST:-hl-server}
os() {
  ssh "$NOVA_HOST" "source ~/kolla-venv/bin/activate && source /etc/kolla/admin-openrc.sh && export OS_PROJECT_NAME=$PROJECT && $1"
}

existing=$(os "openstack security group rule list k3s-sg --ingress --protocol tcp -f value -c 'Port Range' -c 'IP Range'")
for port in 22 6443; do
  for cidr in 10.10.0.0/16 100.64.0.0/10; do
    if grep -q "^$cidr $port:$port\$" <<<"$existing"; then echo "kept    k3s-sg tcp $port from $cidr"
    else
      os "openstack security group rule create k3s-sg --ingress --protocol tcp --dst-port $port --remote-ip $cidr \
        --description 'tailnet via OpenWrt' >/dev/null"
      echo "opened  k3s-sg tcp $port from $cidr"
    fi
  done
done

os "openstack flavor show k6.load >/dev/null 2>&1 || openstack flavor create k6.load --vcpus 4 --ram 4096 --disk 20 \
  --private --project $PROJECT >/dev/null"
if ! os "openstack server show k6-load >/dev/null 2>&1"; then
  os "openstack server create k6-load --flavor k6.load --image '$IMAGE' --network k3s-net --security-group k3s-sg \
    --key-name k3s-key --wait >/dev/null"
  echo "created k6-load"
fi
fip=$(os "openstack server show k6-load -f json -c addresses" \
  | python3 -c 'import json,sys; a=json.load(sys.stdin)["addresses"]["k3s-net"]; print(a[1] if len(a) > 1 else "")')
if [[ -z $fip ]]; then
  fip=$(os "openstack floating ip create $EXT_NET -f value -c floating_ip_address")
  os "openstack server add floating ip k6-load $fip"
fi
echo "k6-load at $fip"

until ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "$SSH_USER@$fip" true 2>/dev/null; do
  sleep 5
done
ssh "$SSH_USER@$fip" "command -v k6 >/dev/null && k6 version | grep -q '${K6_VERSION#v}' || {
  curl -sSL https://github.com/grafana/k6/releases/download/$K6_VERSION/k6-$K6_VERSION-linux-amd64.tar.gz \
    | sudo tar xz -C /usr/local/bin --strip-components=1 k6-$K6_VERSION-linux-amd64/k6; }
  # 1,600 VUs hold that many sockets
  echo '* soft nofile 65536' | sudo tee /etc/security/limits.d/k6.conf >/dev/null
  echo '* hard nofile 65536' | sudo tee -a /etc/security/limits.d/k6.conf >/dev/null
  k6 version | head -n1
  curl -s -o /dev/null -m 5 -w 'virtual IP from k6-load: %{http_code} in %{time_total} s\n' http://$VIP/api/v1/events"

sed -i "s/^LOAD_FIP=.*/LOAD_FIP='$fip'/" homelab.env
echo "homelab.env: LOAD_FIP=$fip; ./demo.sh sale now runs k6 on k6-load"

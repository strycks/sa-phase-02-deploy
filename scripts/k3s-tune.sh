#!/usr/bin/env bash
# Puts k3s/*.yaml into /etc/rancher/k3s/config.yaml.d/ on every node and restarts k3s one node at a time,
# waiting for each to be Ready again so etcd never loses quorum. Running pods are not restarted by this.
set -euo pipefail
cd "$(dirname "$0")/.."
source homelab.env
export KUBECONFIG=${KUBECONFIG:-$HOME/.kube/k3s-demo.yaml}
for n in ${NODES:-1 2 3}; do
  v="FIP_$n"; fip=${!v}
  echo "k3s-$n: config.yaml.d"
  ssh "$SSH_USER@$fip" 'sudo mkdir -p /etc/rancher/k3s/config.yaml.d'
  for f in k3s/*.yaml; do
    ssh "$SSH_USER@$fip" "sudo tee /etc/rancher/k3s/config.yaml.d/$(basename "$f") >/dev/null" <"$f"
  done
  ssh "$SSH_USER@$fip" 'sudo mkdir -p /etc/systemd/journald.conf.d'
  ssh "$SSH_USER@$fip" "sudo tee /etc/systemd/journald.conf.d/volatile.conf >/dev/null" <node/journald-volatile.conf
  # journald's restart can drop the D-Bus connection and report a failure although it restarted
  ssh "$SSH_USER@$fip" 'sudo systemctl restart systemd-journald' || ssh "$SSH_USER@$fip" 'systemctl is-active systemd-journald'
  [[ ${JOURNAL_ONLY:-} ]] && continue
  ssh "$SSH_USER@$fip" 'sudo systemctl restart k3s'
  # another node's API answers while this one restarts
  other=$([[ $n == 1 ]] && echo "$FIP_2" || echo "$FIP_1")
  # wait for this node before touching the next: a flag k3s rejects stops here with the others untouched
  deadline=$((SECONDS + 300))
  sleep 20
  until kubectl --server "https://$other:6443" --request-timeout=5s get node "k3s-$n" --no-headers 2>/dev/null | grep -q " Ready "; do
    if (( SECONDS > deadline )); then
      echo "k3s-$n not Ready after 5 min: stopping. Look at: ssh $SSH_USER@$fip sudo journalctl -u k3s -e" >&2
      exit 1
    fi
    sleep 3
  done
  echo "k3s-$n: Ready"
done

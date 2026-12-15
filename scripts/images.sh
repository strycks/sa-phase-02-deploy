#!/usr/bin/env bash
# Builds the five service images from a sa-phase-02 checkout with Podman and imports them into every node's
# containerd. There is no registry: the manifests use imagePullPolicy Never and the tag is the app commit.
#
#   scripts/images.sh [path to sa-phase-02, default ../sa-phase-02]
#   then: TAG=<printed tag> scripts/render-base.sh, and set the payment-stub tag, commit, push
set -euo pipefail
cd "$(dirname "$0")/.."
source homelab.env
APP=$(cd "${1:-../sa-phase-02}" && pwd)
TAG=$(git -C "$APP" rev-parse --short HEAD)
SERVICES=(sales identity catalogue waiting-room payment-stub)
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT

for s in "${SERVICES[@]}"; do
  echo "build $s:$TAG"
  podman build -q --layers --ignorefile "$PWD/scripts/podman.ignore" --build-arg SERVICE="$s" \
    -t "localhost/ticket/$s:$TAG" "$APP" >/dev/null
done
podman save -m -o "$OUT/images.tar" $(printf "localhost/ticket/%s:$TAG " "${SERVICES[@]}")

for fip in "$FIP_1" "$FIP_2" "$FIP_3"; do
  (scp -q "$OUT/images.tar" "$SSH_USER@$fip:/tmp/ticket-images.tar" &&
   ssh "$SSH_USER@$fip" 'sudo k3s ctr images import /tmp/ticket-images.tar >/dev/null && rm /tmp/ticket-images.tar' &&
   echo "imported on $fip") &
done
wait
echo "tag: $TAG"

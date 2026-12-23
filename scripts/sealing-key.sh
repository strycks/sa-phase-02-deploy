#!/usr/bin/env bash
# The Sealed Secrets controller's private key: the only thing that can open secrets/. Keep the backup off the
# cluster and out of git (a password manager, an encrypted disk).
#
#   scripts/sealing-key.sh backup  [file, default ~/.config/sa-phase-02-deploy/sealing-key.yaml]
#   scripts/sealing-key.sh restore [file]   on a rebuilt cluster, before Argo CD syncs secrets/
set -euo pipefail
FILE=${2:-$HOME/.config/sa-phase-02-deploy/sealing-key.yaml}
SELECTOR=sealedsecrets.bitnami.com/sealed-secrets-key

case "${1:-}" in
  backup)
    install -d -m 0700 "$(dirname "$FILE")"
    (umask 077; kubectl -n kube-system get secret -l "$SELECTOR" -o yaml >"$FILE")
    echo "saved $(grep -c 'tls.key' "$FILE") key(s) to $FILE"
    ;;
  restore)
    kubectl -n kube-system apply -f "$FILE"
    # the controller reads its keys at start
    kubectl -n kube-system rollout restart deployment sealed-secrets-controller 2>/dev/null || true
    ;;
  *) echo "usage: $0 backup|restore [file]" >&2; exit 2 ;;
esac

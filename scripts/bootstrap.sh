#!/usr/bin/env bash
# One-time bootstrap of a fresh cluster: Argo CD, its access to this repository, the Secrets that stay out of
# git, then the root Application. From then on Argo CD syncs everything else from git.
#
#   KUBECONFIG=~/.kube/k3s-demo.yaml scripts/bootstrap.sh
set -euo pipefail
cd "$(dirname "$0")/.."

ARGOCD_CHART_VERSION=10.20.12
DEPLOY_KEY=${DEPLOY_KEY:-$HOME/.ssh/sa-phase-02-deploy-argocd}
REPO=git@github.com:strycks/sa-phase-02-deploy.git

helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm upgrade --install argocd argo/argo-cd --namespace argocd --create-namespace \
  --version "$ARGOCD_CHART_VERSION" --wait \
  --set dex.enabled=false \
  --set notifications.enabled=false \
  --set 'configs.params.server\.insecure=true'

# This repository, read through its read-only deploy key.
kubectl -n argocd create secret generic repo-deploy \
  --from-literal=type=git --from-literal=url="$REPO" \
  --from-file=sshPrivateKey="$DEPLOY_KEY" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n argocd label secret repo-deploy argocd.argoproj.io/secret-type=repository --overwrite >/dev/null

# Strimzi publishes its chart only as OCI.
kubectl -n argocd create secret generic repo-strimzi \
  --from-literal=type=helm --from-literal=name=strimzi --from-literal=url=quay.io/strimzi-helm \
  --from-literal=enableOCI=true \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n argocd label secret repo-strimzi argocd.argoproj.io/secret-type=repository --overwrite >/dev/null

scripts/secrets.sh
kubectl apply -f apps/root.yaml

echo
echo "Argo CD admin password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
echo "UI: kubectl -n argocd port-forward svc/argocd-server 8443:80, then http://localhost:8443"

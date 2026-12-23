#!/usr/bin/env bash
# Writes the cluster's Secrets as SealedSecrets into secrets/, encrypted to the cluster's Sealed Secrets key, for
# Argo CD to sync (app "secrets"): database passwords, the SQL that creates each service's role and schema, the
# two RS256 signing keys, Grafana's admin, and the deploy key Image Updater pushes with. Plain values only pass
# through pipes, never the disk.
#
# Idempotent and never rotates: a sealed file that exists is kept; a Secret already in the cluster (created by
# the old version of this script) is sealed with its live values; only a missing one is generated.
#
#   KUBECONFIG=~/.kube/k3s-demo.yaml scripts/secrets.sh
#
# Needs kubeseal and gh, and the controller running (app "sealed-secrets"). Commit secrets/ afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=secrets
REPO=strycks/sa-phase-02-deploy
mkdir -p "$OUT"
CERT=$(mktemp)
trap 'rm -f "$CERT"' EXIT
kubeseal --fetch-cert >"$CERT"

file() { echo "$OUT/$1-$2.yaml"; }
sealed() { [ -f "$(file "$1" "$2")" ]; }
live() { kubectl -n "$1" get secret "$2" >/dev/null 2>&1; }
password() { openssl rand -hex 24; }

# seal NS NAME: a Secret manifest on stdin -> secrets/NS-NAME.yaml
seal() {
  kubeseal --cert "$CERT" --format yaml >"$(file "$1" "$2")"
}

# seal_live NS NAME: seal an existing Secret's data as it is, and let the controller take it over
seal_live() {
  kubectl -n "$1" get secret "$2" -o json \
    | jq '{apiVersion, kind, type, data, metadata: {name: .metadata.name, namespace: .metadata.namespace}}' \
    | seal "$1" "$2"
  # without this the controller refuses to overwrite a Secret it did not create
  kubectl -n "$1" annotate secret "$2" sealedsecrets.bitnami.com/managed=true --overwrite >/dev/null
  echo "sealed  $1/$2 (live values)"
}

# generic NS NAME --from-literal=... : a new Secret
generic() {
  local ns=$1 name=$2; shift 2
  kubectl -n "$ns" create secret generic "$name" "$@" --dry-run=client -o yaml | seal "$ns" "$name"
  echo "sealed  $ns/$name (new)"
}

# An RSA private key as a JWK Set: what identity and waiting-room read from their key file.
jwks() {
  local pem
  pem=$(openssl genrsa 2048 2>/dev/null)
  openssl rsa -text -noout <<<"$pem" 2>/dev/null | python3 -c '
import base64, json, re, sys, uuid
text = sys.stdin.read()
def field(name):
    m = re.search(name + r":\s*\n((?:\s+[0-9a-f:]+\n)+)", text)
    return int(re.sub(r"[\s:]", "", m.group(1)), 16)
def b64(n):
    raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()
e = int(re.search(r"publicExponent: (\d+)", text).group(1))
key = {"kty": "RSA", "use": "sig", "alg": "RS256", "kid": str(uuid.uuid4()),
       "n": b64(field("modulus")), "e": b64(e), "d": b64(field("privateExponent")),
       "p": b64(field("prime1")), "q": b64(field("prime2")), "dp": b64(field("exponent1")),
       "dq": b64(field("exponent2")), "qi": b64(field("coefficient"))}
print(json.dumps({"keys": [key]}))'
}

# The database group: the init SQL holds the three passwords, so the four are kept, migrated or made together.
DB=(db-sales db-identity db-catalogue ticket-db-init)
count() { local n=0 s; for s in "${DB[@]}"; do if "$1" ticket "$s"; then n=$((n + 1)); fi; done; echo $n; }
if [ "$(count sealed)" = 4 ]; then
  echo "kept    ticket/db-* and ticket/ticket-db-init"
elif [ "$(count live)" = 4 ]; then
  for s in "${DB[@]}"; do sealed ticket "$s" || seal_live ticket "$s"; done
elif [ "$(count sealed)" = 0 ] && [ "$(count live)" = 0 ]; then
  sql=""
  for svc in sales identity catalogue; do
    pw=$(password)
    generic ticket "db-$svc" --from-literal=password="$pw"
    sql+="CREATE ROLE $svc LOGIN PASSWORD '$pw';"$'\n'
    sql+="CREATE SCHEMA $svc AUTHORIZATION $svc;"$'\n'
    # CloudNativePG revokes CONNECT on the app database from PUBLIC, which the postgres image does not
    sql+="GRANT CONNECT ON DATABASE ticket TO $svc;"$'\n'
  done
  generic ticket ticket-db-init --from-literal=init.sql="$sql"
else
  echo "the database Secrets are partly sealed or partly in the cluster: fix by hand (they must match)" >&2
  exit 1
fi

# keep, migrate or make one Secret: one NS NAME -- generator arguments
one() {
  local ns=$1 name=$2; shift 3
  if sealed "$ns" "$name"; then echo "kept    $ns/$name"
  elif live "$ns" "$name"; then seal_live "$ns" "$name"
  else generic "$ns" "$name" "$@"
  fi
}

for svc in identity waiting-room; do
  jwk=""
  sealed ticket "$svc-signing" || live ticket "$svc-signing" || jwk=$(jwks)
  one ticket "$svc-signing" -- --from-literal=jwks.json="$jwk"
done

# Grafana's admin; viewers need no login (apps/children/monitoring.yaml)
one monitoring grafana-admin -- --from-literal=admin-user=admin --from-literal=admin-password="$(password)"

# Image Updater's write access to this repository: a deploy key of its own, so Argo CD's stays read-only.
# insecure=false checks github.com against Argo CD's known hosts.
if sealed argocd image-updater-git; then
  echo "kept    argocd/image-updater-git"
else
  dir=$(mktemp -d)
  ssh-keygen -q -t ed25519 -N "" -C "argocd-image-updater@k3s-demo" -f "$dir/key"
  gh repo deploy-key add "$dir/key.pub" -R "$REPO" --allow-write --title "argocd-image-updater (k3s-demo)" >/dev/null
  generic argocd image-updater-git --from-file=sshPrivateKey="$dir/key" --from-literal=insecure=false
  rm -rf "$dir"
  echo "        its public half is now a write deploy key of $REPO"
fi

{
  echo "# GENERATED by scripts/secrets.sh. Do not edit."
  echo "resources:"
  for f in "$OUT"/*-*.yaml; do echo "  - $(basename "$f")"; done
} >"$OUT/kustomization.yaml"

#!/usr/bin/env bash
# Creates the Secrets of namespace ticket that must not live in git: database passwords, the SQL that creates
# each service's role and schema, and the two RS256 signing keys. Idempotent: an existing Secret is kept, so
# re-running never rotates a password or a key under running pods.
#
#   KUBECONFIG=~/.kube/k3s-demo.yaml scripts/secrets.sh
set -euo pipefail

NS=ticket
kubectl get namespace "$NS" >/dev/null 2>&1 || kubectl create namespace "$NS"

exists() { kubectl -n "$NS" get secret "$1" >/dev/null 2>&1; }
password() { openssl rand -hex 24; }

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

declare -A PW
for svc in sales identity catalogue; do
  if exists "db-$svc"; then
    PW[$svc]=$(kubectl -n "$NS" get secret "db-$svc" -o jsonpath='{.data.password}' | base64 -d)
    echo "kept    db-$svc"
  else
    PW[$svc]=$(password)
    kubectl -n "$NS" create secret generic "db-$svc" --from-literal=password="${PW[$svc]}" >/dev/null
    echo "created db-$svc"
  fi
done

# Same roles and schemas as deploy/postgres/init.sql in sa-phase-02, run once by CloudNativePG at bootstrap.
if exists ticket-db-init; then
  echo "kept    ticket-db-init"
else
  sql=""
  for svc in sales identity catalogue; do
    sql+="CREATE ROLE $svc LOGIN PASSWORD '${PW[$svc]}';"$'\n'
    sql+="CREATE SCHEMA $svc AUTHORIZATION $svc;"$'\n'
    # CloudNativePG revokes CONNECT on the app database from PUBLIC, which the postgres image does not
    sql+="GRANT CONNECT ON DATABASE ticket TO $svc;"$'\n'
  done
  kubectl -n "$NS" create secret generic ticket-db-init --from-literal=init.sql="$sql" >/dev/null
  echo "created ticket-db-init"
fi

for svc in identity waiting-room; do
  if exists "$svc-signing"; then
    echo "kept    $svc-signing"
  else
    kubectl -n "$NS" create secret generic "$svc-signing" --from-literal=jwks.json="$(jwks)" >/dev/null
    echo "created $svc-signing"
  fi
done

# Grafana's admin; viewers need no login (apps/children/monitoring.yaml)
kubectl get namespace monitoring >/dev/null 2>&1 || kubectl create namespace monitoring
if kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  echo "kept    grafana-admin"
else
  kubectl -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin --from-literal=admin-password="$(password)" >/dev/null
  echo "created grafana-admin"
fi

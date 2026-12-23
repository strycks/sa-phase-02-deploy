"""One status line from `kubectl get nodes -o json` and `kubectl get pods,clusters -o json` on stdin (demo.sh watch).
Arguments: the gateway probe ("<status> <seconds>") and the Redis primary's pod name."""
import json
import sys
import time

decoder, text, docs, i = json.JSONDecoder(), sys.stdin.read(), [], 0
while i < len(text):
    if text[i].isspace():
        i += 1
        continue
    doc, i = decoder.raw_decode(text, i)
    docs.append(doc)
now = time.strftime("%H:%M:%S")
if len(docs) < 2:
    print(now, "Kubernetes API unreachable", flush=True)
    sys.exit()
nodes, objs = docs[0]["items"], docs[1]["items"]


def node_ready(n):
    return any(c["type"] == "Ready" and c["status"] == "True" for c in n["status"]["conditions"])


pods = [o for o in objs if o["kind"] == "Pod" and not o["metadata"].get("deletionTimestamp")]


def pod_ready(p):
    # the Ready condition, which the node controller turns False on a dead node; container statuses keep their
    # last report from the kubelet, which is gone
    return any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", []))


def count(pred):
    matching = [p for p in pods if pred(p["metadata"].get("labels", {}))]
    return f"{sum(1 for p in matching if pod_ready(p))}/{len(matching)}"


node_part = " ".join(f"{n['metadata']['name']}:{'up' if node_ready(n) else 'DOWN'}" for n in nodes)
primary = next((o["status"].get("currentPrimary", "?") for o in objs if o["kind"] == "Cluster"), "?")
apps = " ".join(f"{a} {count(lambda l, a=a: l.get('app') == a)}" for a in ["sales", "identity", "catalogue", "waiting-room"])
code, secs = (sys.argv[1].split() + ["000", "0"])[:2]
print(f"{now}  {node_part} | pg {primary} {count(lambda l: 'cnpg.io/cluster' in l)}"
      f" | kafka {count(lambda l: l.get('strimzi.io/pool-name') == 'dual')} | redis {sys.argv[2] or '?'}"
      f" | {apps} | GET /events {code} {float(secs) * 1000:.0f}ms", flush=True)

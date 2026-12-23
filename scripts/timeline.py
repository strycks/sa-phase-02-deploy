"""Records what changes in the cluster, one timestamped line per change (demo.sh timeline).

Each source is polled in its own thread, so a dead API server or a timing-out request delays only itself. After
demo.sh kill-node or kill-pg-primary (which write results/.mark) every line also carries the seconds since the
kill, and a summary follows once sales is back at full strength, or at Ctrl-C.
Arguments: the gateway's base URL, the log file, the mark file, then the nodes' addresses for the Kubernetes API."""
import datetime
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

base, log_path, mark_path, servers = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
lock, state, first = threading.Lock(), {}, {}
log = open(log_path, "a")
mark = {"at": None, "done": False}
started = time.time()


def out(text):
    print(text, flush=True)
    log.write(text + "\n")
    log.flush()


def clock(at):
    return datetime.datetime.fromtimestamp(at).strftime("%H:%M:%S.%f")[:-5]


def say(at, text):
    since = f"+{at - mark['at']:5.1f} s" if mark["at"] and at >= mark["at"] else " " * 8
    out(f"{clock(at)}  {since}  {text}")


def change(key, value, text, at=None, milestone=None):
    """Says text when key's value changed; remembers the first time a milestone is reached after the kill."""
    at = at or time.time()
    with lock:
        if state.get(key) == value:
            return
        known = key in state
        state[key] = value
        say(at, text if known else f"now: {text}")
        if known and milestone and mark["at"] and at >= mark["at"]:
            first.setdefault(milestone, at)


def kubectl(server, *args):
    r = subprocess.run(["kubectl", "--server", f"https://{server}:6443", "--request-timeout=3s", "get", *args, "-o", "json"],
                       capture_output=True, text=True, timeout=6)
    if r.returncode:
        raise OSError(r.stderr.strip())
    return json.loads(r.stdout)


def poll(read, *args):
    at = 0  # which API server; the next one when it does not answer
    while True:
        try:
            read(kubectl(servers[at % len(servers)], *args))
        except (OSError, subprocess.TimeoutExpired, ValueError):
            at += 1
        time.sleep(0.7)


def ready(obj):
    return any(c["type"] == "Ready" and c["status"] == "True" for c in obj["status"].get("conditions", []))


def nodes(doc):
    for n in doc["items"]:
        name, up = n["metadata"]["name"], ready(n)
        change(f"node {name}", up, f"node {name} {'Ready' if up else 'NotReady: Kubernetes noticed'}",
               milestone=None if up else "node marked NotReady")


def vip(doc):
    holder = doc["spec"].get("holderIdentity") or "nobody"
    # a planned move passes through "nobody"; only a new holder counts as the jump
    change("vip", holder, f"virtual IP held by {holder}", milestone=None if holder == "nobody" else "virtual IP on another node")


def postgres(doc):
    p = doc["status"].get("currentPrimary", "?")
    change("pg", p, f"PostgreSQL primary {p}", milestone="standby promoted to primary")


def pods(doc):
    live = [p for p in doc["items"] if not p["metadata"].get("deletionTimestamp")]
    for app in ("sales", "catalogue"):
        mine = [p for p in live if p["metadata"].get("labels", {}).get("app") == app]
        up = sorted(p["metadata"]["name"] + "@" + p["spec"].get("nodeName", "?") for p in mine if ready(p))
        grew = len(up) > state.get(f"{app} n", 0)
        stone = None
        if app == "sales" and grew and up:
            stone = "all sales pods ready" if len(up) >= state.get("sales full", 1) else "first sales pod ready"
        change(app, tuple(up), f"{app} {len(up)}/{len(mine)} ready  {' '.join(up)}", milestone=stone)
        state[f"{app} n"] = len(up)
        if not mark["at"]:
            state[f"{app} full"] = len(up)


def argocd(doc):
    s = doc["status"]
    rev, sync = s["sync"].get("revision", "?")[:7], s["sync"]["status"]
    change("argo sync", (rev, sync), f"Argo CD: ticket {sync} at commit {rev}")
    change("argo health", s["health"]["status"], f"Argo CD: ticket {s['health']['status']}")
    op = s.get("operationState", {})
    change("argo op", (op.get("startedAt"), op.get("phase")), f"Argo CD: sync {op.get('phase')}")


def probe():
    """A request to sales through the virtual IP. Without a login a working sales answers 401."""
    pending = None
    while True:
        at = time.time()
        try:
            code = urllib.request.urlopen(base + "/api/v1/orders/my", timeout=2).status
        except urllib.error.HTTPError as e:
            code = e.code
        except OSError:
            code = 0
        kind = "silent" if code == 0 else "error" if code >= 500 else "ok"
        if pending and pending[0] == kind:  # twice in a row: one slow reply on this disk is not an outage
            text = {"silent": "requests: no answer, they time out", "error": f"requests: error {code} from the gateway, no sales pod ready",
                    "ok": f"requests: sales answers ({code})"}[kind]
            change("probe", kind, text, at=pending[1], milestone="requests reach sales again" if kind == "ok" else None)
        else:
            pending = (kind, at)
        time.sleep(0.5)


def summary():
    if not mark["at"] or not first:
        return
    out("\nSeconds after the kill")
    for name, at in sorted(first.items(), key=lambda x: x[1]):
        out(f"  {at - mark['at']:6.1f} s  {name}")
    out(f"  recorded in {log_path}")


for read, args in ((nodes, ("nodes",)), (vip, ("-n", "kube-system", "lease", "plndr-svcs-lock")),
                   (postgres, ("-n", "ticket", "clusters.postgresql.cnpg.io", "ticket-db")),
                   (pods, ("-n", "ticket", "pods", "-l", "app in (sales,catalogue)")),
                   (argocd, ("-n", "argocd", "applications.argoproj.io", "ticket"))):
    threading.Thread(target=poll, args=(read, *args), daemon=True).start()
threading.Thread(target=probe, daemon=True).start()
try:
    while True:
        time.sleep(0.2)
        if os.path.exists(mark_path):
            at, label = open(mark_path).read().split(" ", 1)
            with lock:
                if float(at) > started and float(at) != mark["at"]:
                    mark.update(at=float(at), done=False)
                    first.clear()
                    say(float(at), f"*** {label.strip()} ***")
        with lock:
            if not mark["done"] and "all sales pods ready" in first and "requests reach sales again" in first:
                mark["done"] = True
                summary()
except KeyboardInterrupt:
    with lock:
        if not mark["done"]:
            summary()

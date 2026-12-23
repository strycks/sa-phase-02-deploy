"""Finds one successful and one failed order in the gateways' access logs and prints each one's trace (demo.sh traces).

Arguments: Jaeger's base URL. Standard input: the gateways' JSON log lines."""
import json
import sys
import urllib.error
import urllib.request

jaeger, orders = sys.argv[1], []
for line in sys.stdin:
    if '"POST"' not in line or '"/api/v1/orders"' not in line:
        continue
    try:
        orders.append(json.loads(line))
    except ValueError:
        pass
orders.sort(key=lambda o: o["@timestamp"])


def spans(trace_id):
    try:
        with urllib.request.urlopen(f"{jaeger}/api/v3/traces/{trace_id}", timeout=5) as r:
            doc = json.load(r)
    except (OSError, ValueError):
        return []
    found = []
    for rs in doc.get("result", {}).get("resourceSpans", []):
        service = next((a["value"].get("stringValue") for a in rs["resource"]["attributes"] if a["key"] == "service.name"), "?")
        for ss in rs["scopeSpans"]:
            for s in ss["spans"]:
                errors = [a["value"].get("stringValue", "") for e in s.get("events", []) for a in e.get("attributes", [])
                          if a["key"] in ("exception.type", "exception.message")]
                found.append((int(s["startTimeUnixNano"]), int(s["endTimeUnixNano"]), service, s["name"], s.get("spanId"),
                              s.get("parentSpanId"), ": ".join(errors)[:110]))
    return sorted(found)


def show(title, matching):
    print(f"\n{title}: {len(matching)} found")
    for o in reversed(matching[-15:]):  # newest first; Jaeger is in memory and may have dropped older ones
        got = spans(o["trace.id"])
        if got:
            break
    else:
        if matching:
            print("  none of the newest is in Jaeger (in memory: lost when its pod restarts)")
        return
    print(f"  {o['@timestamp']}  POST /api/v1/orders -> {o['http.response.status_code']} in {o['event.duration_s'] * 1000:.0f} ms")
    print(f"  trace id  {o['trace.id']}\n  open      {jaeger}/trace/{o['trace.id']}")
    ids = {s[4] for s in got}

    def tree(parent, depth):  # by parent, not by time: the nodes' clocks differ by some milliseconds
        for s in got:
            if s[5] == parent or (parent is None and s[5] not in ids):
                print(f"  {(s[1] - s[0]) / 1e6:8.1f} ms  {'  ' * depth}{s[2]}: {s[3]}{'  !! ' + s[6] if s[6] else ''}")
                tree(s[4], depth + 1)
    tree(None, 0)


print("Each step: duration, service: name")
show("SUCCESS, the Order was placed (201)", [o for o in orders if o["http.response.status_code"] == 201])
show("REFUSED, someone else has the Seat (409): correct, not a fault", [o for o in orders if o["http.response.status_code"] == 409])
show("ERROR, the system failed (5xx)", [o for o in orders if o["http.response.status_code"] >= 500])

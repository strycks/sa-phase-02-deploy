#!/usr/bin/env python3
"""Writes observability/dashboards/: Grafana dashboards for the demo. Re-run after the app's dashboard changes.

  python3 scripts/dashboards.py [path to sa-phase-02, default ../sa-phase-02]

- hot-sale.json: sa-phase-02's deploy/observability/grafana/dashboards/hot-sale.json, with the queries that name
  Compose-only exporters (postgres_exporter, a standalone cAdvisor) rewritten to what the cluster has:
  CloudNativePG's metrics and the kubelet's cAdvisor.
- cnpg.json: CloudNativePG's own dashboard (github.com/cloudnative-pg/grafana-dashboards), fetched as is.
- failover.json: the demo's home screen, built here: nodes, the PostgreSQL primary, ready pods, errors, disk.
"""
import json
import pathlib
import sys
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
APP = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ROOT.parent / "sa-phase-02")
OUT = ROOT / "observability" / "dashboards"
CNPG_URL = "https://raw.githubusercontent.com/cloudnative-pg/grafana-dashboards/main/charts/cluster/grafana-dashboard.json"
DS = {"type": "prometheus", "uid": "prometheus"}

# Compose exporter metric -> cluster metric (CloudNativePG names its metrics cnpg_<query>_<column>)
REWRITES = [
    ("pg_stat_database_xact_commit", "cnpg_pg_stat_database_xact_commit"),
    ("pg_stat_database_xact_rollback", "cnpg_pg_stat_database_xact_rollback"),
    ("pg_stat_activity_count", "cnpg_backends_total"),
    ("pg_locks_count", "cnpg_pg_locks_count"),  # custom query, infra/monitoring.yaml
    ('sum by (name) (rate(container_cpu_usage_seconds_total{name!=""}[$__rate_interval]))',
     'sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="ticket", container!=""}[$__rate_interval]))'),
]


def hot_sale():
    source = APP / "deploy/observability/grafana/dashboards/hot-sale.json"
    text = source.read_text()
    for old, new in REWRITES:
        if json.dumps(old)[1:-1] not in text:
            sys.exit(f"dashboards.py: '{old}' is no longer in {source}; update REWRITES")
        text = text.replace(json.dumps(old)[1:-1], json.dumps(new)[1:-1])
    dashboard = json.loads(text)
    dashboard["uid"] = "hot-sale"
    return dashboard


def panel(title, kind, x, y, w, h, targets, **extra):
    p = {"title": title, "type": kind, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
         "targets": [{"datasource": DS, "refId": chr(65 + i), "expr": e, "legendFormat": f, "instant": kind == "table"}
                     for i, (e, f) in enumerate(targets)]}
    p.update(extra)
    return p


def stat_mapping(texts):
    return [{"type": "value", "options": {str(k): {"text": v[0], "color": v[1]} for k, v in texts.items()}}]


def failover():
    up_down = stat_mapping({1: ("up", "green"), 0: ("DOWN", "red")})
    ready = {"defaults": {"min": 0, "thresholds": {"mode": "absolute", "steps": [
        {"color": "red", "value": None}, {"color": "orange", "value": 1}, {"color": "green", "value": 2}]}}}
    panels = [
        panel("Nodes", "stat", 0, 0, 8, 4,
              [('kube_node_status_condition{condition="Ready", status="true"}', "{{node}}")],
              fieldConfig={"defaults": {"mappings": up_down, "color": {"mode": "thresholds"},
                                        "thresholds": {"mode": "absolute", "steps": [
                                            {"color": "red", "value": None}, {"color": "green", "value": 1}]}}},
              options={"colorMode": "background", "graphMode": "none", "textMode": "value_and_name"}),
        panel("PostgreSQL primary", "stat", 8, 0, 8, 4,
              [('cnpg_pg_replication_in_recovery{namespace="ticket"} == 0', "{{pod}}")],
              fieldConfig={"defaults": {"mappings": stat_mapping({0: ("primary", "blue")})}},
              options={"colorMode": "background", "graphMode": "none", "textMode": "name"}),
        panel("Kafka brokers ready", "stat", 16, 0, 8, 4,
              [('sum(kube_pod_status_ready{namespace="ticket", pod=~"events-dual-.*", condition="true"})', "brokers")],
              fieldConfig={"defaults": {"min": 0, "max": 3, "thresholds": {"mode": "absolute", "steps": [
                  {"color": "red", "value": None}, {"color": "orange", "value": 2}, {"color": "green", "value": 3}]}}},
              options={"colorMode": "background", "graphMode": "none"}),
        panel("Ready pods per service", "stat", 0, 4, 24, 4,
              [(f'sum(kube_deployment_status_replicas_ready{{namespace="ticket", deployment="{d}"}})', d)
               for d in ["sales", "identity", "catalogue", "waiting-room", "payment-stub"]]
              + [('sum(kube_statefulset_status_replicas_ready{namespace="ticket", statefulset="redis"})', "redis"),
                 ('sum(kube_pod_status_ready{namespace="ticket", pod=~"ticket-db-.*", condition="true"})', "postgresql")],
              fieldConfig=ready, options={"colorMode": "background", "graphMode": "area", "textMode": "value_and_name"}),
        panel("Requests by status (all services)", "timeseries", 0, 8, 12, 8,
              [('sum by (status) (rate(http_server_requests_seconds_count{namespace="ticket"}[$__rate_interval]))',
                "{{status}}")]),
        panel("Server errors (5xx share)", "timeseries", 12, 8, 12, 8,
              [('sum(rate(http_server_requests_seconds_count{namespace="ticket", status=~"5.."}[$__rate_interval]))'
                ' / sum(rate(http_server_requests_seconds_count{namespace="ticket"}[$__rate_interval]))', "5xx")],
              # the axis grows past 5% only when the errors do; idle, 0/0 would scale it to 10,000%
              fieldConfig={"defaults": {"unit": "percentunit", "min": 0, "custom": {"axisSoftMax": 0.05}}}),
        panel("Orders placed and paid", "timeseries", 0, 16, 12, 8,
              [('sum by (uri, status) (rate(http_server_requests_seconds_count{job="sales", method="POST",'
                ' uri=~"/api/v1/orders|/api/v1/orders/{orderId}/pay"}[$__rate_interval]))', "{{uri}} {{status}}")]),
        panel("Disk: time every task waited on I/O (node pressure)", "timeseries", 12, 16, 12, 8,
              [('rate(node_pressure_io_stalled_seconds_total[$__rate_interval])'
                ' * on (instance) group_left (nodename) node_uname_info', "{{nodename}}")],
              fieldConfig={"defaults": {"unit": "percentunit", "min": 0, "max": 1}}),
    ]
    return {"uid": "failover", "title": "Failover", "timezone": "browser", "refresh": "5s", "schemaVersion": 39,
            "time": {"from": "now-15m", "to": "now"}, "panels": panels}


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "hot-sale.json").write_text(json.dumps(hot_sale(), indent=1) + "\n")
    with urllib.request.urlopen(CNPG_URL, timeout=30) as r:
        (OUT / "cnpg.json").write_text(json.dumps(json.load(r), indent=1) + "\n")
    (OUT / "failover.json").write_text(json.dumps(failover(), indent=1) + "\n")
    print("wrote", ", ".join(sorted(p.name for p in OUT.glob("*.json"))))


if __name__ == "__main__":
    main()

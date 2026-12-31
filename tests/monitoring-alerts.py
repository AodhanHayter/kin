"""Offline check: python3 tests/monitoring-alerts.py. Runs promtool on kin's alert rules.

Rules come from the evaluated atlas kube-prometheus-stack values, so this
tests what would deploy. Series labels match live scrapes of cert-manager
v1.22, ESO v3.0, Longhorn v1.12 and kube-state-metrics v2.19.
"""

import json
import pathlib
import subprocess
import tempfile

repo = pathlib.Path(__file__).resolve().parent.parent
tools = ["nix", "shell", "--inputs-from", str(repo), "nixpkgs#yq-go", "nixpkgs#prometheus.cli", "-c"]

charts = json.loads(subprocess.check_output([
    "nix", "eval", "--json", f"{repo}#nixosConfigurations.atlas.config.services.k3s.manifests.monitoring.content",
], text=True))
values = next(c["spec"]["valuesContent"] for c in charts if c["kind"] == "HelmChart")
rule_map = json.loads(subprocess.check_output(
    [*tools, "yq", "-o=json", ".additionalPrometheusRulesMap"], input=values, text=True,
))
kin_groups = {key: rule_map[key] for key in ["cert-manager", "external-secrets", "longhorn", "openbao"]}


def cert(metric, name, namespace, value):
    labels = f'name="{name}",namespace="{namespace}",issuer_kind="ClusterIssuer",issuer_name="kin-internal"'
    return {"series": f"{metric}{{{labels}}}", "values": value}


def ready(metric, extra, true, false):
    return [
        {"series": f'{metric}{{{extra},condition="True"}}', "values": true},
        {"series": f'{metric}{{{extra},condition="False"}}', "values": false},
        {"series": f'{metric}{{{extra},condition="Unknown"}}', "values": "0x180"},
    ]


def robustness(volume, pvc, states):
    labels = f'volume="{volume}",pvc="{pvc}",pvc_namespace="monitoring",node="hermes"'
    return [
        {"series": f'longhorn_volume_robustness{{{labels},state="{state}"}}', "values": value}
        for state, value in states.items()
    ]


def alert(labels, summary, description):
    return {"exp_labels": labels, "exp_annotations": {"summary": summary, "description": description}}


bao_ready = 'kube_statefulset_status_replicas_ready{job="kube-state-metrics",namespace="openbao",statefulset="openbao"}'
bao_sealed = 'kube_pod_labels{{job="kube-state-metrics",namespace="openbao",pod="openbao-0",label_openbao_sealed="{}"}}'

tests = [
    {
        "name": "certificates",
        "interval": "1m",
        "input_series": [
            # openbao-server: renewal due at t=0 and missed; 10 days validity left.
            cert("certmanager_certificate_renewal_timestamp_seconds", "openbao-server", "openbao", "0x180"),
            cert("certmanager_certificate_not_after_timestamp_seconds", "openbao-server", "openbao", "864000x180"),
            *ready("certmanager_certificate_ready_status", 'name="openbao-server",namespace="openbao"', "1x180", "0x180"),
            # platform-server: one day of validity left.
            cert("certmanager_certificate_renewal_timestamp_seconds", "platform-server", "fissio-postgres", "9999999999x180"),
            cert("certmanager_certificate_not_after_timestamp_seconds", "platform-server", "fissio-postgres", "93600x180"),
            *ready("certmanager_certificate_ready_status", 'name="platform-server",namespace="fissio-postgres"', "1x180", "0x180"),
            # trust-manager: issuance failing, otherwise healthy.
            cert("certmanager_certificate_renewal_timestamp_seconds", "trust-manager", "trust-manager", "9999999999x180"),
            cert("certmanager_certificate_not_after_timestamp_seconds", "trust-manager", "trust-manager", "9999999999x180"),
            *ready("certmanager_certificate_ready_status", 'name="trust-manager",namespace="trust-manager"', "0x180", "1x180"),
        ],
        "alert_rule_test": [
            {"eval_time": "2h", "alertname": "CertificateNotReady", "exp_alerts": [alert(
                {"severity": "warning", "namespace": "trust-manager", "name": "trust-manager"},
                "Certificate trust-manager/trust-manager is not Ready",
                "cert-manager reports Ready!=True for 15m. Check: kubectl -n trust-manager describe certificate trust-manager",
            )]},
            {"eval_time": "2h", "alertname": "CertificateRenewalOverdue", "exp_alerts": [alert(
                {"severity": "warning", "namespace": "openbao", "name": "openbao-server"},
                "Certificate openbao/openbao-server missed its renewal",
                "Renewal was due 2h 0m 0s ago and has not happened.",
            )]},
            {"eval_time": "2h", "alertname": "CertificateExpiringSoon", "exp_alerts": [alert(
                {"severity": "critical", "namespace": "fissio-postgres", "name": "platform-server"},
                "Certificate fissio-postgres/platform-server expires in 1d 0h 0m 0s",
                "Less than 7 days of validity left; renewal has failed for days.",
            )]},
            # Not yet past the 15m hold.
            {"eval_time": "10m", "alertname": "CertificateNotReady", "exp_alerts": []},
        ],
    },
    {
        "name": "external-secrets",
        "interval": "1m",
        "input_series": [
            *[{"series": f'externalsecret_status_condition{{condition="Ready",name="{n}",namespace="gl-trueup",status="{s}"}}', "values": v}
              for n, s, v in [("ghcr", "False", "1x60"), ("ghcr", "True", "0x60"),
                              ("repo-key", "False", "0x60"), ("repo-key", "True", "1x60"),
                              # Recovers before the 15m hold.
                              ("gl-trueup-secrets", "False", "1x10 0x50"), ("gl-trueup-secrets", "True", "0x10 1x50")]],
            {"series": 'secretstore_status_condition{condition="Ready",name="openbao",namespace="gl-trueup",status="False"}', "values": "1x60"},
            {"series": 'secretstore_status_condition{condition="Ready",name="openbao",namespace="gl-trueup",status="True"}', "values": "0x60"},
        ],
        "alert_rule_test": [
            {"eval_time": "30m", "alertname": "ExternalSecretNotReady", "exp_alerts": [alert(
                {"severity": "warning", "namespace": "gl-trueup", "name": "ghcr"},
                "ExternalSecret gl-trueup/ghcr is failing to sync",
                "Ready=False for 15m; the target Secret is stale or missing. Check: kubectl -n gl-trueup describe externalsecret ghcr",
            )]},
            {"eval_time": "30m", "alertname": "SecretStoreNotReady", "exp_alerts": [alert(
                {"severity": "warning", "namespace": "gl-trueup", "name": "openbao"},
                "SecretStore gl-trueup/openbao is not Ready",
                "ESO cannot use this store (OpenBao auth or reachability). Check: kubectl -n gl-trueup describe secretstore openbao",
            )]},
        ],
    },
    {
        "name": "longhorn",
        "interval": "1m",
        "input_series": [
            *robustness("pvc-a", "loki", {"healthy": "0x60", "degraded": "1x60", "faulted": "0x60"}),
            *robustness("pvc-b", "grafana", {"healthy": "0x60", "degraded": "0x60", "faulted": "1x60"}),
            # Rebuilds within 20m: no alert.
            *robustness("pvc-c", "prometheus", {"healthy": "0x20 1x40", "degraded": "1x20 0x40", "faulted": "0x60"}),
            {"series": 'longhorn_disk_status{condition="ready",condition_reason="",disk="default-disk",node="hermes"}', "values": "0x60"},
            {"series": 'longhorn_disk_status{condition="schedulable",condition_reason="",disk="default-disk",node="hermes"}', "values": "0x60"},
            {"series": 'longhorn_disk_status{condition="ready",condition_reason="",disk="default-disk",node="atlas"}', "values": "1x60"},
        ],
        "alert_rule_test": [
            {"eval_time": "45m", "alertname": "LonghornVolumeDegraded", "exp_alerts": [alert(
                {"severity": "warning", "volume": "pvc-a", "pvc": "loki", "pvc_namespace": "monitoring"},
                "Longhorn volume monitoring/loki is degraded",
                "Volume pvc-a has been missing replicas for 30m.",
            )]},
            {"eval_time": "45m", "alertname": "LonghornVolumeFaulted", "exp_alerts": [alert(
                {"severity": "critical", "volume": "pvc-b", "pvc": "grafana", "pvc_namespace": "monitoring"},
                "Longhorn volume monitoring/grafana is faulted",
                "Volume pvc-b has no healthy replica; its data is unavailable.",
            )]},
            {"eval_time": "45m", "alertname": "LonghornDiskNotReady", "exp_alerts": [alert(
                {"severity": "warning", "node": "hermes", "disk": "default-disk"},
                "Longhorn disk default-disk on hermes is not ready",
                "Replicas on this disk cannot run or rebuild.",
            )]},
        ],
    },
    {
        "name": "openbao-sealed",
        "interval": "1m",
        "input_series": [
            {"series": bao_ready, "values": "0x30"},
            {"series": bao_sealed.format("true"), "values": "1x30"},
        ],
        "alert_rule_test": [
            {"eval_time": "15m", "alertname": "OpenBaoSealed", "exp_alerts": [alert(
                {"severity": "critical", "namespace": "openbao", "pod": "openbao-0"},
                "OpenBao openbao-0 is sealed",
                "The static seal did not unseal it; ExternalSecrets cannot refresh.",
            )]},
            {"eval_time": "15m", "alertname": "OpenBaoUnavailable", "exp_alerts": []},
        ],
    },
    {
        "name": "openbao-down",
        "interval": "1m",
        "input_series": [
            {"series": bao_ready, "values": "1x5 0x25"},
            {"series": bao_sealed.format("false"), "values": "1x30"},
        ],
        "alert_rule_test": [
            {"eval_time": "15m", "alertname": "OpenBaoUnavailable", "exp_alerts": [alert(
                {"severity": "critical", "namespace": "openbao", "statefulset": "openbao", "job": "kube-state-metrics"},
                "OpenBao has no ready server",
                "No openbao pod has passed readiness for 5m; ExternalSecrets cannot refresh.",
            )]},
            {"eval_time": "15m", "alertname": "OpenBaoSealed", "exp_alerts": []},
            {"eval_time": "8m", "alertname": "OpenBaoUnavailable", "exp_alerts": []},
        ],
    },
]

with tempfile.TemporaryDirectory() as tmp:
    rule_files = []
    for key, rules in kin_groups.items():
        path = pathlib.Path(tmp, f"{key}.yaml")
        path.write_text(json.dumps(rules))
        rule_files.append(path.name)
    pathlib.Path(tmp, "tests.yaml").write_text(json.dumps({"rule_files": rule_files, "tests": tests}))
    subprocess.run([*tools, "promtool", "check", "rules", *rule_files], cwd=tmp, check=True)
    subprocess.run([*tools, "promtool", "test", "rules", "tests.yaml"], cwd=tmp, check=True)
print("Alert rules for certificates, ExternalSecrets, Longhorn and OpenBao pass promtool tests.")

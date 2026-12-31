"""Local checks: python3 tests/private-monitoring.py (requires nix; no deployment).

Evaluates atlas with modules/services/monitoring/private.nix, so it passes
before and after kin/monitoring imports it.
"""

import ipaddress
import json
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
config = json.loads(subprocess.check_output([
    "nix", "eval", "--json", "--impure", "--expr", f"""
    let
      flake = builtins.getFlake "{root}";
      hosts = flake.nixosConfigurations;
      base = hosts.atlas.config;
      # Same store path as kin/monitoring's import, so the module system dedupes it.
      atlas = (hosts.atlas.extendModules {{
        modules = [ "${{flake}}/modules/services/monitoring/private.nix" ];
      }}).config;
      unit = atlas.systemd.services.monitoring-tailnet-serve;
    in {{
      manifests = atlas.services.k3s.manifests.monitoring-tailnet.content;
      script = unit.script;
      stop = unit.preStop;
      after = unit.after;
      tcp = atlas.networking.firewall.allowedTCPPorts;
      baseTcp = base.networking.firewall.allowedTCPPorts;
      udp = atlas.networking.firewall.allowedUDPPorts;
      baseUdp = base.networking.firewall.allowedUDPPorts;
      tailscale = atlas.services.tailscale.enable;
      agents = map (name: {{
        hasUnit = builtins.hasAttr "monitoring-tailnet-serve" hosts.${{name}}.config.systemd.services;
        manifests = builtins.attrNames hosts.${{name}}.config.services.k3s.manifests;
      }}) [ "apollo" "hermes" "lenny" "mbp" ];
    }}
    """,
], cwd=root))

assert config["tailscale"]
# Adds no host ports: nothing new on the LAN, Traefik's 80/443 untouched.
assert sorted(config["tcp"]) == sorted(config["baseTcp"])
assert sorted(config["udp"]) == sorted(config["baseUdp"])

services = {m["metadata"]["name"]: m for m in config["manifests"]}
assert set(services) == {"grafana-tailnet", "prometheus-tailnet", "alertmanager-tailnet"}
static_band = ipaddress.ip_network("10.43.0.0/24")
cluster_ips = set()
for name, service in services.items():
    assert service["kind"] == "Service"
    assert service["metadata"]["namespace"] == "monitoring"
    spec = service["spec"]
    assert spec["type"] == "ClusterIP"
    assert "externalIPs" not in spec and "nodePort" not in spec["ports"][0]
    ip = ipaddress.ip_address(spec["clusterIP"])
    # Not kubernetes (.1) or kube-dns (.10).
    assert ip in static_band and str(ip) not in {"10.43.0.1", "10.43.0.10"}
    cluster_ips.add(str(ip))
    assert len(spec["ports"]) == 1
assert len(cluster_ips) == 3
assert services["grafana-tailnet"]["spec"]["selector"] == {
    "app.kubernetes.io/instance": "kube-prometheus-stack",
    "app.kubernetes.io/name": "grafana",
}

expected = {
    3000: f"http://{services['grafana-tailnet']['spec']['clusterIP']}:80",
    9090: f"http://{services['prometheus-tailnet']['spec']['clusterIP']}:9090",
    9093: f"http://{services['alertmanager-tailnet']['spec']['clusterIP']}:9093",
}
serve = sorted(line for line in config["script"].splitlines() if line.startswith("tailscale serve"))
assert serve == sorted(
    f"tailscale serve --bg --yes --https={port} {target}" for port, target in expected.items()
), serve
# Tailnet-only: no Funnel, no plain HTTP, and not the ports Traefik answers on.
assert "funnel" not in config["script"] and "--http=" not in config["script"]
assert not {80, 443} & set(expected)
stop = sorted(line for line in config["stop"].splitlines() if line)
assert stop == sorted(f"tailscale serve --https={port} off || true" for port in expected)
assert "tailscaled.service" in config["after"]

for agent in config["agents"]:
    assert not agent["hasUnit"]
    assert "monitoring-tailnet" not in agent["manifests"]
print("private-monitoring: ok")

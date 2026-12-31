# Tailnet-only HTTPS for the monitoring UIs (see docs/private-monitoring.md).
# atlas' tailscaled terminates TLS with its Let's Encrypt cert for
# atlas-1.tail30507a.ts.net and proxies to fixed-IP ClusterIP Services, which
# are reachable from the node but not routed to the LAN. Avoids 80/443 so
# Traefik on the tailnet address is untouched. Imported by kin/monitoring.
{
  config,
  lib,
  ...
}:
let
  # clusterIP: static band of the 10.43.0.0/16 Service CIDR, so dynamic
  # allocation never takes it. selector/targetPort: copied from the chart's
  # own Services.
  dashboards = {
    grafana = {
      clusterIP = "10.43.0.30";
      httpsPort = 3000;
      port = 80;
      targetPort = "grafana";
      selector = {
        "app.kubernetes.io/instance" = "kube-prometheus-stack";
        "app.kubernetes.io/name" = "grafana";
      };
    };
    prometheus = {
      clusterIP = "10.43.0.31";
      httpsPort = 9090;
      port = 9090;
      targetPort = 9090;
      selector = {
        "app.kubernetes.io/name" = "prometheus";
        "operator.prometheus.io/name" = "kube-prometheus-stack-prometheus";
      };
    };
    alertmanager = {
      clusterIP = "10.43.0.32";
      httpsPort = 9093;
      port = 9093;
      targetPort = 9093;
      selector = {
        "app.kubernetes.io/name" = "alertmanager";
        alertmanager = "kube-prometheus-stack-alertmanager";
      };
    };
  };
in
{
  services.k3s.manifests.monitoring-tailnet.content = lib.mapAttrsToList (name: d: {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      name = "${name}-tailnet";
      namespace = "monitoring";
    };
    spec = {
      type = "ClusterIP";
      inherit (d) clusterIP selector;
      ports = [
        {
          name = "http";
          inherit (d) port targetPort;
        }
      ];
    };
  }) dashboards;

  systemd.services.monitoring-tailnet-serve = {
    description = "Serve monitoring UIs over tailnet HTTPS";
    wantedBy = [ "multi-user.target" ];
    after = [
      "tailscaled.service"
      "tailscaled-autoconnect.service"
    ];
    wants = [ "tailscaled-autoconnect.service" ];
    path = [ config.services.tailscale.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      until tailscale status >/dev/null 2>&1; do sleep 5; done
    ''
    + lib.concatMapStrings (
      d:
      "tailscale serve --bg --yes --https=${toString d.httpsPort} http://${d.clusterIP}:${toString d.port}\n"
    ) (lib.attrValues dashboards);
    # Removing the module (or stopping the unit) removes only these handlers.
    preStop = lib.concatMapStrings (
      d: "tailscale serve --https=${toString d.httpsPort} off || true\n"
    ) (lib.attrValues dashboards);
  };
}

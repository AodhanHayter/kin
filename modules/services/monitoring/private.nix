# Serve supplies the login only for untagged tailnet users and strips spoofed
# headers. Trust that header only on sockets inside a private runtime directory.
{ config, lib, ... }:
let
  dashboards = {
    grafana = 3000;
    prometheus = 9090;
    alertmanager = 9093;
  };
  socket = name: "unix:/run/nginx/${name}.sock";
  tailscale = "${config.services.tailscale.package}/bin/tailscale";
in
{
  imports = [
    ./admin-ca.nix
    ./admin-https.nix
  ];

  services.nginx = {
    enable = true;
    appendHttpConfig = lib.concatStrings (
      lib.mapAttrsToList (
        name: port:
        let
          host = "${if name == "alertmanager" then "alerts" else name}.kin.internal";
        in
        ''
          map $host $dashboard_host_${toString port} {
            default atlas-1.tail30507a.ts.net:${toString port};
            ${host} ${host};
          }
          map $http_origin $expected_origin_${toString port} {
            default https://$dashboard_host_${toString port};
            "" "";
          }
        ''
      ) dashboards
    );
    virtualHosts = lib.mapAttrs (name: port: {
      listen = [ { addr = socket name; } ];
      extraConfig = ''
        access_log off;
        if ($http_origin != $expected_origin_${toString port}) { return 403; }
        if ($http_tailscale_user_login != "aodhan.hayter@gmail.com") { return 403; }
      '';
      locations."/" = {
        # Resolve on demand: k3s can start after nginx, and Service IPs can change.
        extraConfig = ''
          resolver 10.43.0.10 ipv6=off valid=30s;
          set $dashboard kube-prometheus-stack-${name}.monitoring.svc.cluster.local;
          proxy_set_header Host $dashboard_host_${toString port};
          proxy_set_header X-Forwarded-Proto https;
          proxy_set_header Tailscale-User-Login "";
        '';
        proxyPass = "http://$dashboard:${if name == "grafana" then "80" else toString port}";
        proxyWebsockets = name == "grafana";
      };
    }) dashboards;
  };

  # Foreground Serve sessions disappear when their units stop. No Funnel or
  # shared serve-config reset, even on rollback.
  systemd.services = lib.mapAttrs' (
    name: port:
    lib.nameValuePair "monitoring-serve-${name}" {
      description = "Serve ${name} over tailnet HTTPS";
      wantedBy = [ "multi-user.target" ];
      # Serve updates a single config with an ETag. Wait for each registration
      # before starting the next, or concurrent writes can fail activation.
      after = [
        "tailscaled.service"
        "nginx.service"
      ]
      ++ lib.optional (name == "prometheus") "monitoring-serve-grafana.service"
      ++ lib.optional (name == "alertmanager") "monitoring-serve-prometheus.service";
      postStart = ''
        until ${tailscale} serve status --json | grep -qF '${socket name}'; do sleep 0.2; done
      '';
      wants = [
        "tailscaled.service"
        "nginx.service"
      ];
      serviceConfig = {
        ExecStart = "${tailscale} serve --yes --https=${toString port} ${socket name}";
        TimeoutStartSec = 20;
        Restart = "always";
        RestartSec = 10;
      };
    }
  ) dashboards;
}

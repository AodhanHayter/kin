# Atlas terminates private HTTPS. Tailscale delivers the real peer address
# via PROXY, not identity headers, when it forwards raw TCP.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  dashboards = {
    "grafana.kin.internal" = "grafana";
    "prometheus.kin.internal" = "prometheus";
    "alerts.kin.internal" = "alertmanager";
  };
  names = lib.attrNames dashboards;
  issuer = config.clan.core.vars.generators.kin-admin.files;
  dir = "/run/kin-admin";
  tailscale = "${config.services.tailscale.package}/bin/tailscale";
  # Only tailscaled (root) may supply a PROXY header on this loopback port.
  localRule = "OUTPUT -d 127.0.0.1 -p tcp --dport 10443 -m owner ! --uid-owner 0 -j REJECT";
in
{
  services.dnsmasq = {
    enable = true;
    resolveLocalQueries = false;
    settings = {
      interface = "tailscale0";
      except-interface = "lo";
      bind-dynamic = true;
      no-hosts = true;
      no-resolv = true;
      local = "/kin.internal/";
      host-record = "${lib.concatStringsSep "," names},100.85.222.58,60";
    };
  };
  networking.firewall = {
    interfaces.tailscale0 = {
      allowedTCPPorts = [ 53 ];
      allowedUDPPorts = [ 53 ];
    };
    extraCommands = "iptables -w -I ${localRule}";
    extraStopCommands = "iptables -w -D ${localRule} || true";
  };

  systemd.services.kin-admin-cert = {
    description = "Issue or renew the dashboard certificate before nginx starts";
    before = [ "nginx.service" ];
    requiredBy = [ "nginx.service" ];
    startAt = "daily";
    serviceConfig = {
      Type = "oneshot";
      RuntimeDirectory = "kin-admin";
      RuntimeDirectoryMode = "0750";
      RuntimeDirectoryPreserve = "yes";
      Group = config.services.nginx.group;
      WorkingDirectory = dir;
      UMask = "0027";
    };
    path = [ pkgs.openssl ];
    script = ''
      set -eu
      if test -s fullchain.pem && test -s server.key && openssl x509 -in fullchain.pem -checkend 2592000 -noout; then
        exit 0
      fi
      openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
        -subj '/CN=kin dashboards' -keyout next.key -out server.csr
      openssl x509 -req -in server.csr -CA ${issuer."issuer.crt".path} -CAkey ${issuer."issuer.key".path} \
        -days 90 -sha256 -out next.pem -extfile /dev/stdin <<'EXT'
      basicConstraints=critical,CA:FALSE
      keyUsage=critical,digitalSignature
      extendedKeyUsage=serverAuth
      subjectAltName=${lib.concatMapStringsSep "," (name: "DNS:${name}") names}
      EXT
      openssl verify -purpose sslserver -CAfile ${issuer."root.crt".path} -untrusted ${issuer."issuer.crt".path} next.pem
      cat ${issuer."issuer.crt".path} >> next.pem
      chmod 0640 next.key
      mv next.key server.key
      mv next.pem fullchain.pem
      if systemctl is-active --quiet nginx; then systemctl reload --no-block nginx; fi
    '';
  };

  services.nginx = {
    tailscaleAuth = {
      enable = true;
      virtualHosts = names;
    };
    virtualHosts = lib.mapAttrs (host: name: {
      listen = [
        {
          addr = "127.0.0.1";
          port = 10443;
          ssl = true;
          proxyProtocol = true;
        }
      ];
      onlySSL = true;
      sslCertificate = "${dir}/fullchain.pem";
      sslCertificateKey = "${dir}/server.key";
      extraConfig = ''
        access_log off;
        set_real_ip_from 127.0.0.1;
        real_ip_header proxy_protocol;
        if ($realip_remote_addr != 127.0.0.1) { return 403; }
        if ($host != ${host}) { return 421; }
      '';
      locations."/" = {
        # Reuse the same private login check and upstream as the ts.net URL.
        proxyPass = "http://unix:/run/nginx/${name}.sock:";
        proxyWebsockets = name == "grafana";
        extraConfig = ''
          proxy_set_header Host ${host};
          proxy_set_header Tailscale-User-Login $auth_user;
        '';
      };
    }) dashboards;
  };

  systemd.services.monitoring-serve-internal = {
    description = "Forward tailnet HTTPS to the dashboard TLS listener";
    wantedBy = [ "multi-user.target" ];
    after = [
      "monitoring-serve-alertmanager.service"
      "nginx.service"
      "tailscaled.service"
    ];
    wants = [
      "nginx.service"
      "tailscaled.service"
    ];
    serviceConfig = {
      ExecStart = "${tailscale} serve --yes --tcp=443 --proxy-protocol=2 tcp://127.0.0.1:10443";
      Restart = "always";
      RestartSec = 10;
    };
  };
}

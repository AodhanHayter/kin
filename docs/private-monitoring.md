# Private monitoring over Tailscale

Grafana, Prometheus and Alertmanager can be served over verified HTTPS on the tailnet only:

| UI | URL | Backend |
| --- | --- | --- |
| Grafana | `https://atlas-1.tail30507a.ts.net:3000` | `grafana-tailnet` → `10.43.0.30:80` |
| Prometheus | `https://atlas-1.tail30507a.ts.net:9090` | `prometheus-tailnet` → `10.43.0.31:9090` |
| Alertmanager | `https://atlas-1.tail30507a.ts.net:9093` | `alertmanager-tailnet` → `10.43.0.32:9093` |

`modules/services/monitoring/private.nix` adds three ClusterIP Services with fixed addresses and the `monitoring-tailnet-serve` unit on atlas.
The unit runs `tailscale serve --https=<port>` for each UI. Atlas' tailscaled gets the Let's Encrypt certificate for its tailnet name, terminates TLS and proxies to the Service.
No new auth system, controller, DNS record, router rule, host port or tailnet ACL is added.

## Constraints found (read-only, before this change)

- Atlas runs Tailscale 1.98.10 as `atlas-1.tail30507a.ts.net` (the `-1` suffix is a name collision in the tailnet). MagicDNS and HTTPS certificates are enabled. Atlas had no serve or Funnel configuration.
- The tailnet policy lets every tailnet address reach every atlas port. That includes the `fissio-core-*-router` tagged devices, not only your own devices.
- Traefik is a LoadBalancer on ports 80/443 of every node. The `grafana.local`, `prometheus.local` and `alertmanager.local` ingresses are plain HTTP. Through Traefik they are already reachable from the LAN and from the tailnet via any node address with the right `Host` header.
- Atlas listens on nothing at 3000, 9090 or 9093. The Services take addresses from the static band of `10.43.0.0/16`. Only `.1` and `.10` were taken. A server-side dry run accepted all three.
- From the atlas host, the current Grafana, Prometheus and Alertmanager ClusterIPs answered their health checks.

Serve uses neither 80 nor 443, so Traefik and Homebridge keep their routes. No Fissio namespace, Service or tunnel is touched.
ClusterIPs are not routed to the LAN, and atlas advertises no subnet routes. The new path is reachable only through atlas' tailnet address. This is `serve`, not Funnel.

## Phase 1: add the private path

Add one import to `modules/services/monitoring/default.nix`, inside the `nixosModule` attribute set:

```nix
imports = [ ./private.nix ];
```

Do not change the Helm values in this phase. The `.local` names keep working.

Check locally, then deploy atlas:

```fish
python3 tests/private-monitoring.py
devenv shell -- clan machines update atlas
```

Check the deployment from a tailnet device:

```fish
kubectl -n monitoring get endpoints grafana-tailnet prometheus-tailnet alertmanager-tailnet
ssh root@atlas.local tailscale serve status
curl -fsS https://atlas-1.tail30507a.ts.net:3000/api/health
curl -fsS https://atlas-1.tail30507a.ts.net:9090/-/ready
curl -fsS https://atlas-1.tail30507a.ts.net:9093/-/ready
```

Each endpoint must list one pod. `curl` verifies the certificate without `-k`. The first request per hostname can take a few seconds while Tailscale gets the certificate.
From a LAN machine that is not on the tailnet, the three URLs must not answer.

## Phase 2: retire the LAN names

Do this only after phase 1 works from every device you administer from. Make these edits in `default.nix`:

1. Point links at the new URLs. Without the ingresses, the chart would otherwise fall back to internal names:

   ```yaml
   grafana:
     grafana.ini:
       server:
         root_url: https://atlas-1.tail30507a.ts.net:3000/
   prometheus:
     prometheusSpec:
       externalUrl: https://atlas-1.tail30507a.ts.net:9090/
   alertmanager:
     alertmanagerSpec:
       externalUrl: https://atlas-1.tail30507a.ts.net:9093
   ```

2. Set `ingress.enabled: false` for `grafana`, `prometheus` and `alertmanager`. Remove their `hosts`/`paths` entries.
3. Remove the `avahi-alias-grafana`, `avahi-alias-prometheus` and `avahi-alias-alertmanager` units. Keep `services.avahi.publish.userServices` and the 80/443 firewall entries: Homebridge and Traefik still use them.
4. Update the `.local` comments in `default.nix`.

After deploying, alert emails link to the tailnet URL. Grafana keeps its login, and its session cookies move to the new origin, so sign in again once.

## Operator access and recovery

- Admin devices need to be on the tailnet. Break-glass access does not depend on Tailscale:
  `kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80`, or the same for `prometheus` (9090) and `alertmanager` (9093).
- If atlas' tailnet name changes, update the phase 2 URLs. Get the current name with `tailscale status --json | jq -r .Self.DNSName` on atlas. The serve handlers do not depend on the name.
- Roll back by removing the import. Switching stops the unit, which removes only its three handlers (`tailscale serve --https=<port> off`). k3s does not delete applied manifests. Remove the Services with `kubectl -n monitoring delete svc grafana-tailnet prometheus-tailnet alertmanager-tailnet`.
- If the chart changes its pod labels or the Grafana port name, a `*-tailnet` endpoint becomes empty. Copy the selector from the chart's own Service into `private.nix`.

## Remaining exposure

- Prometheus and Alertmanager have no login. Anyone the tailnet policy lets reach atlas can read metrics and create silences. Today that includes the tagged Fissio routers. The same is already true through Traefik. To narrow it, change the tailnet policy so only your user's devices reach `atlas-1` on 3000, 9090 and 9093. This change does not edit the policy.
- Public Certificate Transparency logs record certificate names. Issuing one publishes `atlas-1.tail30507a.ts.net`, not its address or services.

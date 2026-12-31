# Private monitoring over Tailscale

Use an untagged device signed in to the administrator's personal Tailscale account. Grafana also requires its own login.

| Dashboard | Private DNS | Fallback without the private CA |
| --- | --- | --- |
| Grafana | `https://grafana.kin.internal` | `https://atlas-1.tail30507a.ts.net:3000` |
| Prometheus | `https://prometheus.kin.internal` | `https://atlas-1.tail30507a.ts.net:9090` |
| Alertmanager | `https://alerts.kin.internal` | `https://atlas-1.tail30507a.ts.net:9093` |

## Set up private names

1. Deploy Atlas first. Its dnsmasq instance answers on `tailscale0` only. It does not forward queries. Check the HTTPS route before changing DNS:

   ```fish
   curl -fsS --cacert vars/per-machine/atlas/kin-admin/root.crt/value \
     --resolve grafana.kin.internal:443:100.85.222.58 https://grafana.kin.internal/api/health
   ```

2. In [Tailscale DNS](https://login.tailscale.com/admin/dns), add `100.85.222.58` as a **restricted nameserver** for `kin.internal`. Do not replace global nameservers or the Azure DNS rule. Ultimo uses Tailscale DNS. The two Macs also have a dedicated `/etc/resolver/kin.internal` entry from Hearth.
3. Compare the public roots with `cmp vars/per-machine/atlas/kin-admin/root.crt/value ../hearth/certs/kin-admin.crt`. Apply Hearth on Ultimo, Maximo and Mac Mini. On macOS, approve the System keychain change locally. Restart the browser if it cached a certificate error. Grafana needs a new login for the new hostname.
4. From each host, run `curl -fsS https://grafana.kin.internal/api/health`, `curl -fsS https://prometheus.kin.internal/-/ready` and `curl -fsS https://alerts.kin.internal/-/ready`. Do not use `-k`. The fallback URLs remain the targets for generated links.

## Trust and renewal

The Clan generator keeps the public root and a signing certificate restricted to DNS names below `kin.internal`. Only the encrypted signing key goes to Atlas. The root key exists only during generation. The Kubernetes service CA is separate. Never install the signing key on a client.

`kin-admin-cert.service` issues a 90-day certificate at startup. Its daily timer renews it with 30 days left. Check `systemctl status kin-admin-cert.timer` on Atlas. Before the issuer expires, distribute a new root alongside the old one, switch Atlas and verify every client before removing the old trust. Do not regenerate `kin-admin` as part of a rebuild.

## Access checks

On port 443, Serve forwards raw TCP to nginx on loopback. The PROXY header carries the peer address. Only root may connect to that listener. Nginx asks Tailscale who owns that address and replaces the login header before passing the request to the private socket. Do not expose the loopback listener or remove the firewall rule.

On the fallback ports, Serve terminates HTTPS, strips client identity headers and supplies the signed-in user's login. Tagged machines have no login. Both routes check the same login and browser origin on Unix sockets in `/run/nginx`. Keep that directory private to nginx and root.

The tailnet permits tagged routers to reach Atlas. They can connect to Serve but must get HTTP 403. This does not distinguish between different untagged devices signed in as the administrator. Atlas connects to the existing Kubernetes Services over HTTP. Cluster clients with network access can still reach those Services directly. This change protects the external dashboard routes, not all internal traffic.

## Switch from LAN names

1. Run `devenv shell -- python3 tests/private-monitoring.py`. It tests the generated nginx configuration with temporary certificates, simulated identities and a loopback backend. It does not contact Tailscale.
2. Roll out the Serve units before removing the old ingresses. Check `ssh root@atlas.local tailscale serve status --json` and confirm three HTTPS handlers and one TCP forwarder under `Foreground`, with no Funnel. From an administrator device, verify all three URLs without disabling certificate checks:

   ```fish
   curl -fsS https://atlas-1.tail30507a.ts.net:3000/api/health
   curl -fsS https://atlas-1.tail30507a.ts.net:9090/-/ready
   curl -fsS https://atlas-1.tail30507a.ts.net:9093/-/ready
   ```

3. Confirm a different identity cannot open the dashboards. Do not continue if any check fails. Serve needs MagicDNS and HTTPS certificates. The first request can take time while Tailscale obtains a public certificate for Atlas's tailnet name. Certificate transparency logs can publish that name.
4. Roll out the chart and alias changes. Confirm `kubectl -n monitoring get ingress` lists none of the three dashboards. Check that the old Host headers no longer route through Traefik. Sign in to Grafana again. Check the links in [alert emails](alerts.md).

## Recovery

If Tailscale fails, use `kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090` on the administrator machine. For Alertmanager use `svc/kube-prometheus-stack-alertmanager 9093:9093`. For Grafana use `svc/kube-prometheus-stack-grafana 3000:80` and account for the configured HTTPS origin and secure cookies. Do not bind the forward to the LAN.

If the tailnet hostname changes, update `modules/services/monitoring/private.nix` and the chart URLs in `modules/services/monitoring/default.nix`. If the cluster DNS address changes, update the nginx resolver. Stopping a `monitoring-serve-<dashboard>` unit removes its foreground session. Rolling back the chart and alias change reopens LAN access, including unauthenticated Prometheus and Alertmanager. Prefer fixing Serve or using a local forward.

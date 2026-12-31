# Private monitoring over Tailscale

Use an untagged device signed in to the administrator's personal Tailscale account. Grafana also requires its own login.

| Dashboard | URL |
| --- | --- |
| Grafana | `https://atlas-1.tail30507a.ts.net:3000` |
| Prometheus | `https://atlas-1.tail30507a.ts.net:9090` |
| Alertmanager | `https://atlas-1.tail30507a.ts.net:9093` |

Atlas runs a foreground Tailscale Serve session for each dashboard. Serve terminates HTTPS, strips client identity headers and supplies the signed-in user's login. Tagged machines have no login. Nginx checks the login and browser origin before it proxies the request. It listens only on Unix sockets in `/run/nginx`. Keep that directory private to nginx and root. Do not add a TCP listener that trusts the same header.

The tailnet permits tagged routers to reach Atlas. They can connect to Serve but must get HTTP 403. This does not distinguish between different untagged devices signed in as the administrator. Atlas connects to the existing Kubernetes Services over HTTP. Cluster clients with network access can still reach those Services directly. This change protects the external dashboard routes, not all internal traffic.

## Switch from LAN names

1. Run `python3 tests/private-monitoring.py`. It tests the generated nginx configuration with synthetic headers and a loopback backend. It does not contact Tailscale.
2. Roll out the Serve units before removing the old ingresses. Check `ssh root@atlas.local tailscale serve status` and confirm three HTTPS handlers, no Funnel. From an administrator device, verify all three URLs without disabling certificate checks:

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

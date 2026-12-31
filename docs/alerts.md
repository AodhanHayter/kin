# Platform alerts

`kin/monitoring` adds these rules to kube-prometheus-stack through
`additionalPrometheusRulesMap`. Alertmanager emails them like the chart's
own rules. Run `python3 tests/monitoring-alerts.py` after changing them. The
test evaluates Atlas's chart values and runs `promtool` unit tests. It needs no
cluster.

| Alert | Severity | Fires when |
| --- | --- | --- |
| `CertificateNotReady` | warning | A cert-manager Certificate is not Ready for 15m |
| `CertificateRenewalOverdue` | warning | Renewal is over 1h late, for 15m |
| `CertificateExpiringSoon` | critical | Less than 7 days of validity left, for 15m |
| `ExternalSecretNotReady` | warning | An ExternalSecret is `Ready=False` for 15m |
| `SecretStoreNotReady` | warning | A SecretStore is `Ready=False` for 15m |
| `LonghornVolumeDegraded` | warning | A volume has been missing replicas for 30m |
| `LonghornVolumeFaulted` | critical | A volume has no healthy replica for 2m |
| `LonghornDiskNotReady` | warning | A Longhorn disk is not ready for 10m |
| `OpenBaoSealed` | critical | The OpenBao pod is sealed for 2m |
| `OpenBaoUnavailable` | critical | No ready OpenBao server for 5m, while not sealed |

## Metric sources

- **cert-manager:** a ServiceMonitor scrapes the controller Service on
  `http-metrics`.
- **Longhorn:** a ServiceMonitor scrapes every `longhorn-manager` behind
  `longhorn-backend`. Each manager reports only the volumes and nodes it owns.
- **External Secrets:** a PodMonitor scrapes the controller's `metrics` port.
  The ESO chart does not create a metrics Service.
- **OpenBao:** kube-state-metrics provides these signals. OpenBao's Kubernetes
  service registration sets the `openbao-sealed` pod label.
  `metricLabelsAllowlist` exports it as `kube_pod_labels{label_openbao_sealed}`.
  Readiness uses `bao status`, which fails when OpenBao is sealed. So readiness
  covers both a down pod and a sealed pod. `OpenBaoUnavailable` does not fire
  while `OpenBaoSealed` names the cause. OpenBao's own `/v1/sys/metrics` needs
  a token or `unauthenticated_metrics_access`, so it is not scraped.

The cert-manager and ESO monitors use `honorLabels`. This keeps the object's
own `namespace` label instead of the exporter's namespace.

## Left to the chart rules

- `TargetDown` covers a stopped exporter.
- `KubeStatefulSetReplicasMismatch` and `KubePodNotReady` also fire for OpenBao
  after 15m, as warnings. `OpenBaoUnavailable` is the earlier critical signal.
- `KubeNodeNotReady` covers lost nodes. `KubePersistentVolumeFillingUp` covers
  full PVCs. Longhorn node conditions are not alerted separately.

## Not covered

- The `kin-internal` CA comes from clan vars, not from a cert-manager
  Certificate. Its expiry is not alerted. See [internal-tls](internal-tls.md).
- ClusterSecretStores and PushSecrets have no rules. kin has none.
- Longhorn backup failures and backup age have no rules.
- If the node running a volume's engine is lost, its manager stops reporting
  that volume. Until Longhorn moves the volume, node alerts cover this gap.
- A sealed pod label can be stale if OpenBao dies while sealed.
  `OpenBaoSealed` then keeps firing in place of `OpenBaoUnavailable`.

# Bonneville development storage

Use synthetic data only. The four Blob accounts use different keys, but Azurite and Bonneville each hold all four. This does not test Azure managed identities or isolate tenants from a compromised process.

## Prepare the cluster without deploying Fissio

This stage needs no access to the application repository. Do not register a GitHub key, connect Flux, generate Blob credentials or apply an application overlay.

1. Before a cluster update, [inspect the backup records](volume-recovery.md#inspect-the-backup-records). Make sure that Kubernetes Secret encryption is active on Atlas. Take fresh OpenBao and etcd snapshots.
2. Make sure that the internal issuer and approver work. The new OpenBao server needs the Secret `openbao/openbao-server` to start. Before the server rolls, enable the `kin.local/internal-tls=enabled` label on the `openbao` namespace and issue the certificate from the kin manifest. Wait for `certificate/openbao-server` to report Ready. If issuance fails, keep the existing server running.
   After approval, run these commands from the kin checkout before publishing the server change. Set `ctx` to the intended context.

   ```fish
   set ctx default
   kubectl --context $ctx label namespace openbao kin.local/internal-tls=enabled --overwrite
   nix eval --json .#nixosConfigurations.atlas.config.services.k3s.manifests.openbao-certificate.content | kubectl --context $ctx apply --server-side -f -
   kubectl --context $ctx -n openbao wait --for=condition=Ready certificate/openbao-server --timeout=3m
   ```

3. After the approved cluster update, allow a short interruption while the single OpenBao server restarts. Confirm that `openbao-0` is unsealed and the existing ExternalSecrets still refresh. The External Secrets controller and snapshot jobs use HTTPS on port 8243. Only processes inside the server pod can use HTTP on port 8200. If the server cannot start, revert the chart change without replacing its data or unseal key.
4. Confirm that `azurite-encrypted`, the immutable `longhorn-system/azurite-volume-key` Secret and the `nightly-backup` job exist. Never regenerate the Clan volume key. Keep its encrypted source and your recovery key separate from the backups.

Stop here until the application deployment is approved. No Azurite volume or pod is needed at this stage.

## Deploy storage separately

1. Apply the Fissio development namespace baseline. Make sure that `fissio-storage` has its quota, default-deny policy and `kin-internal` CA ConfigMap.
2. Run `fish scripts/azurite-accounts.fish default` with the intended kubectl context instead of `default` if different. It creates the account keys only if absent. It grants `fissio-storage/openbao-reader` read access only to `secret/data/fissio/dev/storage/azurite`. Back up OpenBao again. Do not print or copy the account keys to Git.
3. Follow `infra/kubernetes/README.md` in Fissio. Check the Longhorn volume is encrypted, has three healthy replicas and is selected by `nightly-backup`.

## Rotate the Blob credentials

Stop Bonneville jobs. Run `fish scripts/azurite-accounts.fish --rotate default` once. It replaces all four account keys at the current OpenBao version. Force the ExternalSecret to refresh with `kubectl -n fissio-storage annotate externalsecret azurite-accounts force-sync=(date +%s) --overwrite`. Check that its refresh time and the target Secret's resource version changed. Restart `deployment/azurite` in `fissio-storage`. Refresh any approved consumers and restart them before resuming jobs. Check the new keys can read existing data and the old keys fail. Take another OpenBao snapshot. Rotating Blob credentials does not rotate the volume key.

## Restore

Longhorn backs up the whole claim to Garage nightly and keeps 14 backups. The backup can miss recent writes. Azurite keeps metadata in files, so check both the listing and the contents of a known blob in each account after recovery.

[Restore a separate claim](volume-recovery.md) with the `azurite` option. Never mount the live volume in the test pod. Run the same Blob image against the restored claim with disposable keys for the same account names, a test certificate and no network access except the test client. Verify each account can read its marker over HTTPS and that crossed keys fail. Keep the live claim until the replacement passes these checks.

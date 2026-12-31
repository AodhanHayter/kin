# Bonneville development storage

Use synthetic data only. The four Blob accounts use different keys, but Azurite and Bonneville each hold all four. This does not test Azure managed identities or isolate tenants from a compromised process.

## First deployment

1. Apply the Fissio development namespace baseline. Check that `fissio-storage` has its quota, default-deny policy and `kin-internal` CA ConfigMap.
2. Before updating OpenBao, take a snapshot. Check the internal issuer and approver first: the server now needs `openbao/openbao-server` to start. Allow a short interruption while the single server restarts. Wait for the certificate, check that `openbao-0` is unsealed and verify the existing ExternalSecrets still refresh. Port 8243 adds verified HTTPS. Existing clients on 8200 have not moved.
3. Check `azurite-encrypted`, the immutable `longhorn-system/azurite-volume-key` Secret and the `nightly-backup` job. Never regenerate the Clan volume key. Keep its encrypted source and your recovery key separate from the backups.
4. Run `fish scripts/azurite-accounts.fish default` with the intended kubectl context instead of `default` if different. It creates the account keys only if absent. It grants `fissio-storage/openbao-reader` read access only to `secret/data/fissio/dev/storage/azurite`. Back up OpenBao again. Do not print or copy the account keys to Git.
5. Follow `infra/kubernetes/README.md` in Fissio. Check the Longhorn volume is encrypted, has three healthy replicas and is selected by `nightly-backup`.

## Rotate the Blob credentials

Stop Bonneville jobs. Run `fish scripts/azurite-accounts.fish --rotate default` once. It replaces all four account keys at the current OpenBao version. Force the ExternalSecret to refresh with `kubectl -n fissio-storage annotate externalsecret azurite-accounts force-sync=(date +%s) --overwrite`. Check that its refresh time and the target Secret's resource version changed. Restart `deployment/azurite` in `fissio-storage`. Refresh any approved consumers and restart them before resuming jobs. Check the new keys can read existing data and the old keys fail. Take another OpenBao snapshot. Rotating Blob credentials does not rotate the volume key.

## Restore

Longhorn backs up the whole claim to Garage nightly and keeps 14 backups. The backup can miss recent writes. Azurite keeps metadata in files, so check both the listing and the contents of a known blob in each account after recovery.

Follow the isolated volume restore procedure in [PostgreSQL](postgres.md), substituting `azurite-encrypted` and `azurite-volume-key`. Never mount the live volume in the test pod. Run the same Blob image against the restored claim with disposable keys for the same account names, a test certificate and no network access except the test client. Verify each account can read its marker over HTTPS and that crossed keys fail. Keep the live claim until the replacement passes these checks.

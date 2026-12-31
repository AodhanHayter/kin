# Rehearse recovery of an encrypted volume

Run this procedure as a cluster operator from the kin repository. Use Fish inside `devenv shell`. You need access to Garage through Longhorn and the original Clan key for the volume. Do not regenerate that key.

The rehearsal creates a separate, single-replica copy. It does not switch a service to the copy or test a full cluster rebuild. Garage on Lenny holds the only backup copy outside Longhorn.

## Inspect the backup records

Use the intended Kubernetes context instead of `default` if different.

```fish
set ctx default
kubectl --context $ctx get nodes
python3 tests/backups.py $ctx
```

The script reads Kubernetes resources without requesting Secrets or making changes. It reports the following gaps:

- Longhorn cannot reach Garage, or it did not synchronize in the last hour.
- The latest OpenBao snapshot job did not succeed, or the last success is more than seven hours old.
- The latest ready etcd snapshot in Garage is more than 13 hours old or predates a data claim.
- A volume lacks encryption, three healthy replicas or a completed encrypted nightly backup in the last 26 hours.

The script skips Azurite until it has a claim. A manual backup can support a rehearsal, but it cannot prove that the scheduler works. The nightly job runs at 03:00 on the control plane's New York clock. A successful job for another volume does not count.

If the etcd snapshot predates the claim, do not rely on it to recover the claim or its credentials. Before a planned change, take a fresh encrypted etcd snapshot and confirm that the remote copy exists. Keep the original k3s server token separate. A successful OpenBao job does not prove that its snapshot can be restored.

## Prepare a plan without changing the cluster

1. Find the source volume in the `VOLUME` column of the claim. Match it to the volume in the recovery record, not just the application name. For Azurite, look up `azurite` in `fissio-storage` instead.

```fish
kubectl --context $ctx -n fissio-postgres get pvc -l cnpg.io/cluster=platform,role=primary
set source_volume pvc-REPLACE
kubectl --context $ctx -n longhorn-system get backups.longhorn.io -l backup-volume=$source_volume
```

2. Select a completed backup that includes a known synthetic marker. Record the marker outside the volume. Replace `backup-REPLACE` with that backup's name. For Azurite, change `postgres` to `azurite` so the copy uses the correct key.

```fish
set backup backup-REPLACE
set plan (kubectl --context $ctx -n longhorn-system get backups.longhorn.io $backup -o json | python3 scripts/restore-plan.py postgres $source_volume)
```

3. If the script reports an error, stop. Otherwise, inspect `restore.json` and `bind.json` in the directory that `echo $plan` identifies. Confirm the backup URL, exact byte count, encryption key name and new `kin-restore-` name. No Secret values go into the files. The script compares the recorded namespace and volume when the backup includes them. Manual backups can omit the namespace. Only a successful mount confirms the key.

## Restore the copy after approval

1. Set `copy` to the new `kin-restore-` name from `restore.json`. Use `create`, not `apply`. If any name already exists, stop and generate a new plan. Do not reuse an existing namespace.

```fish
set copy kin-restore-REPLACE
kubectl --context $ctx create -f $plan/restore.json
kubectl --context $ctx -n longhorn-system get volumes.longhorn.io $copy -o custom-columns=STATE:.status.state,RESTORE:.status.restoreRequired,ENCRYPTED:.spec.encrypted
```

2. Wait until the volume is `detached`, `RESTORE` is `false`, and `ENCRYPTED` is `true`. If the restore fails, inspect the Longhorn volume events. Do not bind or mount an incomplete copy.
3. Bind the new volume to the `recovery` claim. Confirm that the claim lists the new volume name, not the source.

```fish
kubectl --context $ctx create -f $plan/bind.json
kubectl --context $ctx -n $copy wait --for=jsonpath='{.status.phase}'=Bound pvc/recovery --timeout=2m
kubectl --context $ctx -n $copy get pvc/recovery
```

4. Keep the default-deny network policy. Run the [PostgreSQL](postgres.md#rehearse-recovery-before-use) or [Azurite](azurite.md#restore) test in the new namespace. Use a restricted pod with no automatic service account token. Do not create a Service or change a live endpoint. Record the backup ID, snapshot time, recovery time and marker result.
5. After the rehearsal, stop the test pod and confirm that the copy detaches. Confirm the namespace, claim, persistent volume and Longhorn volume names against the plan before removing any resources. The `Retain` policy leaves the Longhorn copy on disk after claim deletion. Remove only the rehearsal resources, including the retained copy. Do not remove the source volume, backup or encryption key.

Reference: [Longhorn 1.12 restore procedure](https://longhorn.io/docs/1.12.0/snapshots-and-backups/backup-and-restore/restore-from-a-backup/).

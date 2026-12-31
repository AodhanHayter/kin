# PostgreSQL storage and recovery

Kin runs CloudNativePG in `cnpg-system`. Its database role bindings cover `fissio-postgres` and its own namespace. The operator still has cluster permissions to read nodes and image catalogs and update admission webhooks. Only the cluster operator can deploy or change it.

## Before deployment

1. On Atlas, run `k3s secrets-encrypt status`. If encryption is off, stop. Protect the etcd snapshots before you deploy the volume key. Kin sends both etcd snapshots and Longhorn backups to Garage. An unencrypted etcd snapshot can contain the key that unlocks the volume backup. Keep the k3s server token separate from those backups. Protect older snapshots too.
2. Apply the namespace baseline in `fissio-platform/infra/kubernetes/environments/dev` and wait for the quotas. The chart creates a Role in `fissio-postgres`. It cannot install before that namespace exists.
3. Deploy kin. Check that every node has `cryptsetup` and the `dm_crypt` kernel module. On Atlas, check `systemctl is-active postgres-volume-key`. Never regenerate the `postgres-volume-key` clan variable. The immutable Secret in `longhorn-system` and all existing backups depend on it.
4. Run these checks. The last two commands must print `no`.

```sh
kubectl -n cnpg-system rollout status deployment/cloudnative-pg
kubectl get storageclass postgres-encrypted
kubectl -n longhorn-system get backuptarget default
kubectl auth can-i get secrets -n longhorn-system --as=system:serviceaccount:cnpg-system:cloudnative-pg
kubectl auth can-i get secrets -n cert-manager --as=system:serviceaccount:cnpg-system:cloudnative-pg
```

Apply the separate PostgreSQL overlay from the Fissio repository. Do not grant application CI permission to change the Cluster, create pods in either namespace or use the volume key.

## Check backups

The `postgres-encrypted` storage class keeps three replicas and retains the volume if someone deletes the claim. It assigns the existing `nightly-backup` job. Longhorn backs up encrypted blocks to Garage on Lenny and keeps 14 backups. This is a snapshot of one volume, not continuous archiving. Keep PostgreSQL data and its write-ahead log on that volume. A restore loses writes after the last successful snapshot. Garage has only one copy.

Run the [read-only backup checks](volume-recovery.md#inspect-the-backup-records). After the first scheduled run, find the volume and its latest backup:

```sh
kubectl -n fissio-postgres get pvc -l cnpg.io/cluster=platform
kubectl -n longhorn-system get volumes.longhorn.io -l recurring-job.longhorn.io/nightly-backup=enabled -o custom-columns=VOLUME:.metadata.name,ENCRYPTED:.spec.encrypted,HEALTH:.status.robustness,BACKUP:.status.lastBackup,AT:.status.lastBackupAt
kubectl -n longhorn-system get backups.longhorn.io
```

Match the claim's volume to the second list. Check that it is encrypted and healthy. Match its latest backup to a completed backup in the third list. If either check fails, do not rely on the backup.

## Rehearse recovery before use

Use a synthetic marker committed before the backup. [Restore the backup into a new Longhorn volume](volume-recovery.md#prepare-a-plan-without-changing-the-cluster). Use the original encryption key and a separate claim in an isolated recovery namespace. Never attach the original claim to a second server. Keep the recovery copy off the application network.

Start the same PostgreSQL image with the restored data directory and its write-ahead log. Allow crash recovery to finish. Check the marker, database owners, tenant comments and access restrictions. Record the backup ID, snapshot time and recovery time. Do not change the application endpoint during a rehearsal. A completed backup alone does not prove that this restore works.

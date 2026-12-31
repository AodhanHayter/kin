# Separate Garage credentials

Lenny imports four keys from Clan through a local admin socket. Only root can open the directory. The unit creates a fresh admin token on each Garage start. The key material goes through files and stdin, not command arguments. Atlas loads each pair into one Kubernetes Secret.

| Garage key | Bucket | Kubernetes Secret |
| --- | --- | --- |
| `kin-longhorn` | `longhorn-backups` | `longhorn-system/longhorn-backup-credentials` |
| `kin-etcd` | `etcd-snapshots` | `kube-system/etcd-s3-config` |
| `kin-loki` | `loki-chunks` | `monitoring/loki-s3` |
| `kin-openbao` | `openbao-snapshots` | `openbao/openbao-snapshot-s3` |

The keys grant read and write access, not ownership. This isolates Kubernetes consumers, not the root account on a node. The shared Clan generators cover all machines. The S3 connection to Lenny still uses HTTP.

## Migrate without interrupting existing clients

1. Before deploying, confirm a recent etcd snapshot and OpenBao snapshot. Record the active bucket IDs privately. Some old buckets share aliases with newer buckets. Never recreate, rename or delete a bucket during this migration.
2. Deploy the provisioning revision on Lenny first. Do not switch Atlas to the new keys yet. Allow a short interruption while Garage restarts. Confirm that `garage` and `garage-provision` are active and the same buckets still contain the expected objects.
3. From the kin checkout, run `ssh root@lenny.local fish --no-config < tests/garage-permissions.fish`. It expects four successful listings and twelve access denials. If it fails, stop before switching any client.
4. Deploy the consumer changes on Atlas. Confirm that `longhorn-backup-credentials`, `openbao-secrets` and `loki-s3-secret` are active. Restart the Loki StatefulSet once with `kubectl -n monitoring rollout restart statefulset/loki`. Its running process does not reload environment variables after a Secret change.
5. Confirm that the Longhorn backup target synchronizes with Garage, Loki writes and reads logs, and new OpenBao and etcd snapshots reach their respective buckets. Check that the clients use the new Secrets before retiring the original key. Do not print credentials or send them to logs.

## Retire the original key separately

Provisioning does not revoke `kin-backup` or renew its grants. After confirming the new consumers, expire the old key as a separate operator action. Expire the key itself rather than removing grants by bucket alias. This covers the old buckets too.

On Lenny as root, use Bash with the same RPC environment as the Garage service:

```bash
set -euo pipefail
set -a
. /run/secrets/vars/garage-rpc-secret/env
set +a
test "$(garage key info kin-backup | sed -n 's/^Key ID:[[:space:]]*//p')" = "$(< /run/secrets/vars/garage-backup-key/access-key-id)"
garage key set --expires-in 1s kin-backup >/dev/null
```

Repeat the client checks. Do not delete the old key or run `garage key delete-expired` during the rollback window. If a client still depends on it, run `garage key set --never-expires kin-backup >/dev/null` in the same shell before rolling back Atlas. Recheck Loki after a restart. Do not regenerate keys to resolve a mismatch.

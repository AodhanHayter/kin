# Rehearse control-plane recovery

Atlas is the only k3s server. It runs embedded etcd with `--secrets-encryption`, and it uploads etcd snapshots to Garage on Lenny. To recover Atlas, you need two things: a snapshot and the original server token. The token is the `k3s-token` Clan var. The token decrypts the bootstrap data in the snapshot. That data includes the Secret encryption key. Without the token, you cannot read the Secrets in the snapshot.

## Run the offline rehearsal

Run this from the kin repository in `devenv shell`. It needs no cluster, credentials or real snapshots.

```fish
python3 tests/recovery-control-plane.py
```

The script builds the k3s package pinned for Atlas. It starts that package in a rootless user, network, mount and PID namespace (`unshare -Urnmpf --mount-proc`). The namespace has a loopback link and a dummy link at `192.0.2.1` (TEST-NET). It has no route off the host. All data goes in a new `/tmp/kin-recovery-*` directory. A private overlay on `/etc` receives the k3s writes to `/etc/rancher`. The script removes the directory when it exits. Set `KIN_RECOVERY_KEEP=1` to keep the directory and its logs.

The script does the following, with a random synthetic token and Secret:

1. It starts a `--cluster-init --secrets-encryption` server and creates the `recovery-marker` Secret.
2. It takes an etcd snapshot. It confirms that the snapshot has the Secret key with an `aescbc` envelope and no plaintext value.
3. It deletes the whole data directory, the local snapshots and the kubeconfig.
4. It tries to restore with a different token. k3s refuses ("bootstrap data already found and encrypted with different token") and does not recover the original encryption key.
5. It runs `--cluster-reset --cluster-reset-restore-path` with the original token in a new data directory. It confirms that the restored encryption configuration matches the original.
6. It starts the restored server, reads `recovery-marker` and compares the value.
7. It creates another Secret and takes a new snapshot. It confirms that both Secrets are still encrypted.

A pass prints `Encrypted Secret restored from snapshot after total control-plane loss.` It takes about 40 seconds.

### Limits

- The rehearsal runs the server without an agent, so it has no Node, kubelet, CNI, Longhorn or Helm charts. `k3s secrets-encrypt status` needs a Node, so the script reads the snapshot instead.
- It uses a local snapshot, not `--etcd-s3`. It does not test Garage, the `etcd-s3-config` Secret or downloads with `--etcd-s3`.
- It passes the token with `--token`. Atlas uses `tokenFile` from the Clan var.
- k3s 1.35.7 exits with status 0 after a restore with the wrong token. Check the log and the key, not only the exit status.
- It does not cover OpenBao, Longhorn volumes or agent rejoin. See [volume recovery](volume-recovery.md) for Longhorn.

## Rehearse OpenBao recovery separately

Run `bash tests/recovery-openbao.sh` with Podman. It uses the pinned OpenBao 2.7.4 image. Podman may download the image first. The disposable container has no external network, host mounts or real credentials.

The test creates a synthetic static seal and a marker in KV, saves a Raft snapshot, and restores it into a newly initialized data directory. It confirms that a different key leaves the server sealed and that the original key recovers the marker after a restart. This tests Raft and the seal, not Kubernetes authentication, the snapshot job or Garage.

A real restore replaces all OpenBao data and authorization rules. Keep the original `openbao/unseal-key` and a current snapshot. Isolate the restored server before allowing clients back. Check that no obsolete broad `eso` role or policy returned and that each application can read only its approved paths.

## Recover Atlas

This procedure changes the live cluster. Run it only during a real recovery or an approved rehearsal. Read the [k3s etcd snapshot](https://docs.k3s.io/cli/etcd-snapshot) and [secrets-encrypt](https://docs.k3s.io/cli/secrets-encrypt) pages first.

Do not print the token or any Secret value. Use files and compare values without echoing them.

1. Confirm that `clan vars list atlas` shows `k3s-token`. Do not regenerate it. With a new token, you cannot use the snapshots. On Atlas, the token is in `/run/secrets/vars/k3s-token/token`.
2. Choose a snapshot in the `etcd-snapshots` bucket in Garage. Snapshots from before the encryption migration can contain plaintext Secrets.
3. Copy that snapshot to a local file on Atlas, in a root-only directory outside `/var/lib/rancher/k3s/server/db`. Confirm that its size and checksum match the copy in Garage.
4. Stop k3s. Move `/var/lib/rancher/k3s/server/db` aside, but keep the staged snapshot. Do not delete the old directory.
5. Run `k3s server --cluster-reset --cluster-reset-restore-path=<local snapshot> --token-file=/run/secrets/vars/k3s-token/token --etcd-s3=false --secrets-encryption`. The `etcd-s3-config` Secret does not exist until the datastore is restored, so do not use S3 for the restore. Then start the k3s service without `--cluster-reset`.
6. Run `k3s secrets-encrypt status`. Confirm that encryption is enabled. Compare the hash of a known Secret value with a hash that you recorded before the loss. Do not print the value.
7. Check the agents. If they do not rejoin, follow the k3s restore notes for agents.

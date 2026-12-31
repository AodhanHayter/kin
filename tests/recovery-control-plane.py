"""Rehearse k3s control-plane recovery offline with synthetic data.

Runs atlas's pinned k3s server in a disposable rootless namespace with no
route off the host. Run it in `devenv shell` (for kubectl). It writes an
encrypted Secret, takes an etcd snapshot, deletes the whole data dir, rejects
a restore with the wrong token, restores with the right token and reads the
Secret back. No cluster, credentials or real snapshots.
"""

import base64
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

repo = Path(__file__).resolve().parents[1]

if os.environ.get("KIN_RECOVERY_NS") != "1":
    k3s = subprocess.run(
        ["nix", "build", "--no-link", "--print-out-paths",
         f"{repo}#nixosConfigurations.atlas.config.services.k3s.package"],
        check=True, capture_output=True, text=True,
    ).stdout.strip() + "/bin/k3s"
    # User, net, mount and pid namespaces: no host network, and every k3s child dies with us.
    os.execvpe("unshare", ["unshare", "-Urnmpf", "--mount-proc", sys.executable, __file__],
               {**os.environ, "KIN_RECOVERY_NS": "1", "KIN_K3S": k3s})

if os.getpid() != 1:
    sys.exit("Refusing to change networking outside the disposable PID namespace")
k3s = os.environ["KIN_K3S"]
# The API server rejects a loopback endpoint, so give it a TEST-NET address on a dummy link.
for ip in [["link", "set", "lo", "up"], ["link", "add", "kin0", "type", "dummy"],
           ["addr", "add", "192.0.2.1/32", "dev", "kin0"], ["link", "set", "kin0", "up"]]:
    subprocess.run(["ip", *ip], check=True)
scratch = Path(tempfile.mkdtemp(prefix="kin-recovery-"))
# k3s writes /etc/rancher; a private overlay keeps the host /etc untouched.
for layer in ["etc-upper", "etc-work"]:
    (scratch / layer).mkdir()
subprocess.run(["mount", "-t", "overlay", "overlay", "-o",
                f"lowerdir=/etc,upperdir={scratch}/etc-upper,workdir={scratch}/etc-work", "/etc"],
               check=True)
kubeconfig = scratch / "kubeconfig.yaml"
token = secrets.token_hex(32)
marker = "synthetic-" + secrets.token_hex(16)
# Matches the atlas flags that matter here; components a server-only test cannot run are off.
server_flags = [
    "--secrets-encryption", "--disable-agent", "--node-ip=192.0.2.1",
    "--disable=traefik,servicelb,local-storage,metrics-server,coredns",
    "--disable-cloud-controller", "--disable-network-policy", "--disable-helm-controller",
    "--etcd-disable-snapshots", f"--write-kubeconfig={kubeconfig}",
]


def server(data, secret, *extra, log):
    return subprocess.Popen(
        [k3s, "server", f"--data-dir={data}", f"--token={secret}", *server_flags, *extra],
        stdout=open(scratch / log, "w"), stderr=subprocess.STDOUT,
    )


def kubectl(*args):
    # devenv's kubectl: `k3s kubectl` would unpack into /var/lib/rancher.
    return subprocess.run(["kubectl", f"--kubeconfig={kubeconfig}", *args],
                          capture_output=True, text=True)


def ready(proc):
    for _ in range(180):
        assert proc.poll() is None, f"k3s exited {proc.returncode}"
        check = kubectl("get", "--raw", "/readyz?verbose")
        if check.returncode == 0:
            return
        time.sleep(1)
    raise AssertionError(f"k3s not ready in 180s: {check.stdout}{check.stderr}")


def stop(proc):
    proc.terminate()
    proc.wait(60)


def snapshot(data, name):
    saved = subprocess.run([k3s, "etcd-snapshot", "save", f"--data-dir={data}", f"--name={name}"],
                           capture_output=True, text=True)
    assert saved.returncode == 0, saved.stderr
    (path,) = (data / "server/db/snapshots").glob(f"{name}-*")
    return Path(shutil.copy(path, scratch / name))


# `k3s secrets-encrypt status` needs a Node, so read the etcd snapshot instead.
def assert_encrypted(path, name, value):
    blob = path.read_bytes()
    assert f"/registry/secrets/default/{name}".encode() in blob
    assert value.encode() not in blob, f"{name} stored in plaintext"
    assert b"k8s:enc:aescbc:v1:" in blob


def create_secret(name, value):
    made = kubectl("create", "secret", "generic", name, f"--from-literal=marker={value}")
    assert made.returncode == 0, made.stderr


try:
    original = scratch / "original"
    proc = server(original, token, "--cluster-init", log="original.log")
    ready(proc)
    create_secret("recovery-marker", marker)
    backup = snapshot(original, "before-loss")
    stop(proc)
    assert_encrypted(backup, "recovery-marker", marker)
    encryption_config = (original / "server/cred/encryption-config.json").read_bytes()

    # Lose the whole control plane: data dir, kubeconfig and local snapshots.
    shutil.rmtree(original)
    kubeconfig.unlink()

    wrong = server(scratch / "wrong", secrets.token_hex(32), "--cluster-reset",
                   f"--cluster-reset-restore-path={backup}", log="wrong-token.log")
    wrong.wait(180)  # k3s 1.35 exits 0 here, so check the refusal and the key instead.
    assert "encrypted with different token" in (scratch / "wrong-token.log").read_text()
    assert (scratch / "wrong/server/cred/encryption-config.json").read_bytes() != encryption_config

    restored = scratch / "restored"
    reset = server(restored, token, "--cluster-reset",
                   f"--cluster-reset-restore-path={backup}", log="reset.log")
    assert reset.wait(300) == 0, (scratch / "reset.log").read_text()[-3000:]
    # The token decrypts the bootstrap data, which carries the original encryption key.
    assert (restored / "server/cred/encryption-config.json").read_bytes() == encryption_config

    proc = server(restored, token, log="restored.log")
    ready(proc)
    got = kubectl("get", "secret", "recovery-marker", "-o", "jsonpath={.data.marker}")
    assert got.returncode == 0, got.stderr
    assert base64.b64decode(got.stdout).decode() == marker
    after = "synthetic-" + secrets.token_hex(16)
    create_secret("after-restore", after)
    later = snapshot(restored, "after-restore")
    stop(proc)
    assert_encrypted(later, "recovery-marker", marker)
    assert_encrypted(later, "after-restore", after)
    print("Encrypted Secret restored from snapshot after total control-plane loss. "
          "Wrong token rejected; original key restored; new Secrets still encrypted.")
finally:
    if os.environ.get("KIN_RECOVERY_KEEP") == "1":
        print(f"logs kept in {scratch}")
    else:
        shutil.rmtree(scratch, ignore_errors=True)

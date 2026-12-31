"""Render an isolated recovery plan from Longhorn Backup JSON on stdin. No cluster access."""

import argparse
import json
import re
import secrets
import sys
import tempfile
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("system", choices=["postgres", "azurite"])
parser.add_argument("volume", help="original Longhorn volume name from the recovery record")
args = parser.parse_args()
backup = json.load(sys.stdin)
if backup.get("kind") != "Backup" or backup.get("apiVersion") != "longhorn.io/v1beta2":
    parser.error("Supply a Longhorn v1beta2 Backup")
status = backup.get("status", {})
backup_name = backup["metadata"]["name"]
size = status.get("volumeSize", "")
if not re.fullmatch(r"pvc-[a-f0-9-]+", args.volume) or not re.fullmatch(r"[a-z0-9-]+", backup_name):
    parser.error("Invalid volume or backup name")
if status.get("state") != "Completed" or not isinstance(size, str) or not re.fullmatch(r"[1-9][0-9]*", size):
    parser.error("Use a completed backup with its original byte count")
labels = status.get("labels") or {}
if labels.get("volume-encrypted") != "enabled":
    parser.error("The backup does not report encryption")
# Manual backups can omit this label. Scheduled backups include the source claim.
if "KubernetesStatus" in labels:
    origin = json.loads(labels["KubernetesStatus"])
    expected = "fissio-postgres" if args.system == "postgres" else "fissio-storage"
    if origin.get("namespace") != expected or origin.get("pvName") != args.volume:
        parser.error("The recorded namespace or persistent volume does not match")
url = f"s3://longhorn-backups@garage/?backup={backup_name}&volume={args.volume}"
if status.get("volumeName") != args.volume or status.get("url") != url or status.get("backupTargetName") != "default":
    parser.error("The backup does not match the source volume and Garage target")

name = f"kin-restore-{secrets.token_hex(5)}"
key = {"name": f"{args.system}-volume-key", "namespace": "longhorn-system"}
volume = {
    "apiVersion": "longhorn.io/v1beta2", "kind": "Volume",
    "metadata": {"name": name, "namespace": "longhorn-system"},
    "spec": {
        "fromBackup": url, "size": size, "encrypted": True, "numberOfReplicas": 1,
        "frontend": "blockdev", "dataEngine": "v1", "restoreVolumeRecurringJob": "disabled",
    },
}
namespace = {
    "apiVersion": "v1", "kind": "Namespace",
    "metadata": {"name": name, "labels": {"pod-security.kubernetes.io/enforce": "restricted"}},
}
network = {
    "apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
    "metadata": {"namespace": name, "name": "default-deny"},
    "spec": {"podSelector": {}, "policyTypes": ["Ingress", "Egress"]},
}
# Bind both ends explicitly. No other claim can select this copy.
claim = {"name": "recovery", "namespace": name}
shared = {"storageClassName": f"{args.system}-encrypted", "accessModes": ["ReadWriteOnce"]}
pv = {
    "apiVersion": "v1", "kind": "PersistentVolume", "metadata": {"name": name},
    "spec": {
        **shared, "capacity": {"storage": size}, "persistentVolumeReclaimPolicy": "Retain",
        "claimRef": claim,
        "csi": {
            "driver": "driver.longhorn.io", "volumeHandle": name, "fsType": "ext4",
            "volumeAttributes": {"encrypted": "true"},
            "nodeStageSecretRef": key, "nodePublishSecretRef": key, "nodeExpandSecretRef": key,
        },
    },
}
pvc = {
    "apiVersion": "v1", "kind": "PersistentVolumeClaim", "metadata": claim,
    "spec": {**shared, "volumeName": name, "resources": {"requests": {"storage": size}}},
}

folder = Path(tempfile.mkdtemp(prefix="kin-plan-"))
for stage, items in [("restore", [namespace, network, volume]), ("bind", [pv, pvc])]:
    manifest = {"apiVersion": "v1", "kind": "List", "items": items}
    (folder / f"{stage}.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(folder)

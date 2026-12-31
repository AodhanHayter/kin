"""Exercise the recovery plan offline. No cluster or keys required."""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

script = Path(__file__).resolve().parents[1] / "scripts/restore-plan.py"
source = "pvc-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
backup = {
    "apiVersion": "longhorn.io/v1beta2", "kind": "Backup", "metadata": {"name": "backup-test"},
    "status": {
        "state": "Completed", "volumeSize": "8589934592", "volumeName": source,
        "labels": {"volume-encrypted": "enabled"}, "backupTargetName": "default",
        "url": f"s3://longhorn-backups@garage/?backup=backup-test&volume={source}",
    },
}

with tempfile.TemporaryDirectory() as scratch:
    def render(system, **changes):
        return subprocess.run(
            [sys.executable, script, system, source], env={**os.environ, "TMPDIR": scratch},
            input=json.dumps({**backup, "status": backup["status"] | changes}), text=True, capture_output=True,
        )

    for changes in [{"state": "Pending"}, {"volumeName": "pvc-aaa"}, {"labels": {}},
                    {"url": "s3://other"}, {"volumeSize": "8Gi"}]:
        assert render("postgres", **changes).returncode == 2
    labels = {"volume-encrypted": "enabled", "KubernetesStatus": json.dumps({
        "namespace": "fissio-storage", "pvName": source,
    })}
    assert render("postgres", labels=labels).returncode == 2
    assert not list(Path(scratch).iterdir())
    names = set()
    for system in ["postgres", "azurite"]:
        result = render(system, labels=labels) if system == "azurite" else render(system)
        assert result.returncode == 0, result.stderr
        folder = Path(result.stdout.strip())
        ns, policy, volume = json.loads((folder / "restore.json").read_text())["items"]
        pv, pvc = json.loads((folder / "bind.json").read_text())["items"]
        name = ns["metadata"]["name"]
        assert name not in names and name != source
        names.add(name)
        assert ns["metadata"]["labels"]["pod-security.kubernetes.io/enforce"] == "restricted"
        assert policy["metadata"]["namespace"] == name == pvc["metadata"]["namespace"]
        assert policy["spec"] == {"podSelector": {}, "policyTypes": ["Ingress", "Egress"]}
        assert volume["spec"]["encrypted"] and volume["spec"]["fromBackup"] == backup["status"]["url"]
        assert volume["metadata"]["name"] == name == pv["spec"]["csi"]["volumeHandle"]
        assert pv["spec"]["persistentVolumeReclaimPolicy"] == "Retain"
        assert pv["spec"]["claimRef"] == pvc["metadata"]
        assert pv["metadata"]["name"] == pvc["spec"]["volumeName"]
        assert pv["spec"]["csi"]["nodeStageSecretRef"]["name"] == f"{system}-volume-key"
print("Both plans isolate the copy. Incomplete, mismatched and unencrypted backups rejected.")

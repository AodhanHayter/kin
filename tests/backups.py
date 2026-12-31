"""Check backup records without reading Secrets or changing the cluster."""

import argparse
import json
import subprocess
from datetime import datetime, timedelta, timezone

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("context", help="kubectl context to inspect")
context = parser.parse_args().context
now = datetime.now(timezone.utc)
failures = []


def get(*args):
    return json.loads(subprocess.check_output(
        ["kubectl", "--context", context, "get", *args, "-o", "json"], text=True,
    ))


def check(ok, message):
    print("OK" if ok else "FAIL", message)
    if not ok:
        failures.append(message)


def recent(timestamp, hours):
    return bool(timestamp) and timedelta(0) <= now - datetime.fromisoformat(timestamp) <= timedelta(hours=hours)


lh = ["-n", "longhorn-system"]
target = get(*lh, "backuptargets.longhorn.io/default")
check(target["spec"]["backupTargetURL"] == "s3://longhorn-backups@garage/" and
      target["status"]["available"] and recent(target["status"].get("lastSyncedAt"), 1),
      "Longhorn synchronized with Garage in the last hour")
job = get(*lh, "recurringjobs.longhorn.io/nightly-backup")["spec"]
check(job["task"] == "backup" and job["cron"] == "0 3 * * *" and job["retain"] == 14,
      "Longhorn runs nightly at 03:00 and retains 14 backups")

bao = get("-n", "openbao", "cronjob/openbao-snapshot")["status"]
success = bao.get("lastSuccessfulTime")
check(recent(success, 7) and success >= bao.get("lastScheduleTime", ""),
      f"OpenBao snapshot job last succeeded: {success}")

snapshots = get("etcdsnapshotfiles.k3s.cattle.io")["items"]
etcd = max((s["status"]["creationTime"] for s in snapshots
            if s["spec"]["location"].startswith("s3://etcd-snapshots/") and s["status"].get("readyToUse")), default=None)
check(recent(etcd, 13), f"Latest ready etcd snapshot in Garage: {etcd}")

for system, namespace, selector in [
    ("postgres", "fissio-postgres", ["-l", "cnpg.io/cluster=platform,role=primary,cnpg.io/pvcRole=PG_DATA"]),
    ("azurite", "fissio-storage", ["--field-selector", "metadata.name=azurite"]),
]:
    claims = get("-n", namespace, "pvc", *selector)["items"]
    if not claims and system == "azurite":
        print("SKIP No Azurite claim yet")
        continue
    if len(claims) != 1 or claims[0]["status"]["phase"] != "Bound":
        check(False, f"Expected one bound data claim in {namespace}")
        continue
    pvc = claims[0]
    check(etcd and etcd > pvc["metadata"]["creationTimestamp"],
          f"etcd snapshot is newer than {namespace}/{pvc['metadata']['name']}")
    name = pvc["spec"]["volumeName"]
    volume = get(*lh, "volumes.longhorn.io", name)
    check(pvc["spec"]["storageClassName"] == f"{system}-encrypted" and volume["spec"]["encrypted"] and
          volume["spec"]["numberOfReplicas"] == 3 and volume["status"]["robustness"] == "healthy" and
          volume["metadata"]["labels"].get("recurring-job.longhorn.io/nightly-backup") == "enabled",
          f"{name}: encrypted, healthy, three replicas and nightly backup enabled")
    backups = get(*lh, "backups.longhorn.io", "-l", f"backup-volume={name},backup-target=default")["items"]
    nightly = max((b["status"]["snapshotCreatedAt"] for b in backups
                   if b["status"].get("state") == "Completed" and b["status"]["volumeName"] == name and
                   b["status"].get("labels", {}).get("volume-encrypted") == "enabled" and
                   b["status"]["labels"].get("RecurringJob") == "nightly-backup"), default=None)
    check(recent(nightly, 26), f"{name}: latest completed encrypted nightly snapshot: {nightly}")

raise SystemExit(bool(failures))

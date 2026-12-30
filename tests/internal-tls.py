"""Post-install check: python3 tests/internal-tls.py CONTEXT. Creates one temporary namespace."""

import argparse
import base64
import json
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("context", help="kubectl context to test")
context = parser.parse_args().context


def kubectl(*args, manifest=None):
    return subprocess.check_output(
        ["kubectl", "--context", context, *args],
        input=json.dumps(manifest) if manifest else None, text=True,
    ).strip()


namespace = kubectl("create", "-f", "-", "-o", "jsonpath={.metadata.name}", manifest={
    "apiVersion": "v1", "kind": "Namespace",
    "metadata": {"generateName": "kin-tls-test-", "labels": {"kin.local/internal-tls": "enabled"}},
})
try:
    for name, domain in [("valid", namespace), ("foreign", "kube-system")]:
        kubectl("create", "-f", "-", manifest={
            "apiVersion": "cert-manager.io/v1", "kind": "Certificate",
            "metadata": {"namespace": namespace, "name": name},
            "spec": {
                "issuerRef": {"name": "kin-internal", "kind": "ClusterIssuer"},
                "secretName": name, "duration": "720h",
                "dnsNames": [f"test.{domain}.svc.cluster.local"],
                "usages": ["digital signature", "server auth"],
            },
        })
    kubectl("-n", namespace, "wait", "--timeout=60s", "--for=create", "certificaterequest/foreign-1")
    for resource, condition in [("certificate/valid", "Ready"), ("certificaterequest/foreign-1", "Denied")]:
        kubectl("-n", namespace, "wait", "--timeout=90s", f"--for=condition={condition}", resource)
    kubectl("-n", namespace, "wait", "--timeout=60s", "--for=create", "configmap/kin-internal")
    bundle = json.loads(kubectl("-n", namespace, "get", "configmap/kin-internal", "-o", "json"))
    leaf = kubectl("-n", namespace, "get", "certificaterequest/valid-1", "-o", "jsonpath={.status.certificate}")
    with tempfile.NamedTemporaryFile(mode="w") as roots:
        roots.write(bundle["data"]["ca.crt"])
        roots.flush()
        subprocess.run([
            "openssl", "verify", "-CAfile", roots.name, "-purpose", "sslserver",
            "-verify_hostname", f"test.{namespace}.svc.cluster.local",
        ], input=base64.b64decode(leaf), check=True)
    print("Service certificate verified against the namespace CA bundle. Cross-namespace request denied.")
finally:
    kubectl("delete", "namespace", namespace, "--wait=false")

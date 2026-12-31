# HTTPS between Kubernetes services

`kin/internal-tls` gives services certificates for names of the form `<service>.<namespace>.svc.cluster.local`. It does not turn HTTP servers into HTTPS servers, change public DNS, or install a root on the nodes. The application or its proxy must serve HTTPS. Clients must verify both the certificate and the service name.

## Connect a service

1. In the deployment repository, add the label `kin.local/internal-tls: enabled` to the server namespace and each client namespace. Only the operator controls this label. Trust-manager copies the public CA into the `kin-internal` ConfigMap in each labeled namespace, under `ca.crt`.
2. Add a `Certificate` in the server namespace. For example, for the `api` Service in `payments`:

   ```yaml
   apiVersion: cert-manager.io/v1
   kind: Certificate
   metadata:
     name: api
     namespace: payments
   spec:
     secretName: api-tls
     issuerRef:
       name: kin-internal
       kind: ClusterIssuer
       group: cert-manager.io
     dnsNames: [api.payments.svc.cluster.local]
     duration: 720h
     usages: [digital signature, server auth]
     privateKey:
       rotationPolicy: Always
   ```

3. Mount the `api-tls` Secret read-only in the HTTPS server. Use `tls.crt` and `tls.key`. Mount the `kin-internal` ConfigMap in each client and use `ca.crt` for this connection. Never give a client the server's private key.
4. Connect to `https://api.payments.svc.cluster.local` on the Service's HTTPS port. Allow that connection in the client and server network policies. A certificate grants no network access.
5. Reload the server when the Secret changes and the clients when the ConfigMap changes. Mount the directories, not individual files with `subPath`, so Kubernetes can update them.

Cert-manager renews service certificates. The approval policy requires an explicit duration of at most 2,160 hours (90 days). It checks every DNS name against the request namespace. It does not look up whether the Service exists. Keep permission to create `Certificate` resources with the deployment operator: it can request any service name in that namespace.

## Check a deployment

The charts and their webhooks can take a few minutes to start. Run these checks against the intended cluster:

```sh
kubectl -n kube-system get helmchart cert-manager cert-manager-approver-policy trust-manager
kubectl get clusterissuer,certificaterequestpolicy,bundle
```

`kin-internal` must be ready as an issuer and a policy, and synced as a bundle. The smoke test creates one temporary namespace, verifies a service certificate against the distributed CA, checks that a request for another namespace is denied, then deletes the test namespace. Replace `CONTEXT` with the name from `kubectl config get-contexts`.

```sh
devenv shell -- python3 tests/internal-tls.py CONTEXT
```

If a request stays pending, check the namespace label and `kubectl describe certificaterequest -n <namespace> <name>`. Automatic approval is disabled cluster-wide. A new issuer needs its own approval policy. Do not approve a pending request just to clear it.

## OpenBao clients

The External Secrets controller and the OpenBao snapshot job use `https://openbao.openbao.svc.cluster.local:8243`. They trust the public CA in the `kin-internal` ConfigMap. The server accepts traffic from those pods only. A client namespace does not need direct access to OpenBao. The readiness probe and local CLI use HTTP on the pod's loopback interface.

When migrating from HTTP, deploy the client changes before restricting the server. Wait for `configmap/kin-internal` in `gl-trueup` and `openbao`. Confirm that all three ExternalSecrets refresh and a new snapshot job succeeds. Inspect the CronJob's explicit `BAO_ADDR` variable, which overrides the chart's HTTP default in the ConfigMap. If either client fails, fix its CA or endpoint before continuing.

After the server rollout, repeat both checks. If you must roll back, restore the previous listener and ingress access before reverting the clients. Do not remove the CA bundle. Before adding a second OpenBao server, allow peer traffic and review the advertised service address.

## Protect and replace the CA

Atlas syncs the `internal-ca` clan variable into the `cert-manager/kin-internal` TLS Secret. The private key is encrypted in Git. Protect access to the live Secret and the cluster backups as access to the signing key. Keep this CA separate from the Kubernetes API CA.

For recovery, restore the same clan variable. Do not regenerate it during a rebuild. Cert-manager does not renew this root. Check its expiry with `openssl x509 -in vars/per-machine/atlas/internal-ca/ca.crt/value -noout -enddate`.

For a planned rotation, distribute both public roots in the Bundle before changing the signer. Verify that clients have loaded both. Switch the signer, renew all service certificates and reload the servers. Remove the old root only after every server presents a chain to the new root. Changing the signing Secret alone does not reissue existing certificates.

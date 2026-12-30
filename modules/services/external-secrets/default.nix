# kin/external-secrets — External Secrets Operator (ESO): copies secrets from
# OpenBao (kin/openbao) into ordinary Kubernetes Secrets, so app repos hold only
# a reference. ESO logs in with its own ServiceAccount (OpenBao role `eso`,
# read-only on secret/), so there is no credential to store here.
#
# In an app repo, for a value saved with `bao kv put secret/myapp API_KEY=...`:
#   apiVersion: external-secrets.io/v1
#   kind: ExternalSecret
#   metadata: { name: myapp-env }
#   spec:
#     refreshInterval: 5m
#     secretStoreRef: { kind: ClusterSecretStore, name: openbao }
#     target: { name: myapp-env }
#     dataFrom: [ { extract: { key: myapp } } ]
#
# The store is cluster-wide: anyone who can create an ExternalSecret in any
# namespace can read any app secret, except in the namespaces it excludes below.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/external-secrets";
  manifest.description = "External Secrets Operator, syncing OpenBao into k8s Secrets.";
  manifest.categories = [ "System" ];

  roles.default = {
    description = "Deploy the External Secrets Operator from this server.";
    perInstance =
      { ... }:
      {
        nixosModule =
          { ... }:
          let
            namespace = "external-secrets";
          in
          {
            services.k3s.manifests = {
              external-secrets.content = [
                {
                  apiVersion = "v1";
                  kind = "Namespace";
                  metadata.name = namespace;
                }
                {
                  apiVersion = "helm.cattle.io/v1";
                  kind = "HelmChart";
                  metadata = {
                    name = "external-secrets";
                    namespace = "kube-system";
                  };
                  spec = {
                    repo = "https://charts.external-secrets.io";
                    chart = "external-secrets";
                    version = "3.0.0";
                    targetNamespace = namespace;
                  };
                }
              ];

              # Own file: it fails and retries until the chart has installed the
              # CRD and its webhook is up.
              external-secrets-store.content = {
                apiVersion = "external-secrets.io/v1";
                kind = "ClusterSecretStore";
                metadata.name = "openbao";
                # Namespaces deployed from repos others can push to get their own
                # SecretStore instead (see kin/gl-trueup).
                spec.conditions = [
                  {
                    namespaceSelector.matchExpressions = [
                      {
                        key = "kubernetes.io/metadata.name";
                        operator = "NotIn";
                        values = [ "gl-trueup" ];
                      }
                    ];
                  }
                ];
                # ESO has no OpenBao provider; its docs say to use the Vault one.
                spec.provider.vault = {
                  server = "http://openbao.openbao.svc.cluster.local:8200";
                  path = "secret";
                  version = "v2";
                  auth.kubernetes = {
                    mountPath = "kubernetes";
                    role = "eso";
                    serviceAccountRef = {
                      name = "external-secrets";
                      inherit namespace;
                    };
                  };
                };
              };
            };
          };
      };
  };
}

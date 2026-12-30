# kin/external-secrets — install the operator only. Each app supplies a namespaced
# SecretStore with an OpenBao role limited to its own path (see kin/gl-trueup).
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
            services.k3s.manifests.external-secrets.content = [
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
          };
      };
  };
}

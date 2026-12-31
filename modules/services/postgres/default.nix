# The operator and encrypted backup storage belong to kin. Fissio owns the
# restricted namespace and the Cluster. Apply the namespace before this chart.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/postgres";
  manifest.description = "Run CloudNativePG for the shared development database.";
  manifest.categories = [ "System" ];

  roles.default = {
    description = "Install the database operator.";
    perInstance =
      { ... }:
      {
        nixosModule =
          { ... }:
          {
            services.k3s.manifests.postgres-operator.content = {
              apiVersion = "helm.cattle.io/v1";
              kind = "HelmChart";
              metadata = {
                name = "cloudnative-pg";
                namespace = "kube-system";
              };
              spec = {
                repo = "https://cloudnative-pg.github.io/charts";
                chart = "cloudnative-pg";
                version = "0.30.0";
                targetNamespace = "cnpg-system";
                createNamespace = true;
                valuesContent = builtins.toJSON {
                  config = {
                    clusterWide = false;
                    data.WATCH_NAMESPACE = "fissio-postgres";
                  };
                };
              };
            };
          };
      };
  };
}

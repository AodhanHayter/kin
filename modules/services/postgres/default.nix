# The operator and encrypted backup storage belong to kin. Fissio owns the
# restricted namespace and the Cluster. Apply the namespace before this chart.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/postgres";
  manifest.description = "Run CloudNativePG for the shared development database.";
  manifest.categories = [ "System" ];

  roles.default = {
    description = "Install the database operator and provision Longhorn encryption.";
    perInstance =
      { ... }:
      {
        nixosModule =
          { config, pkgs, ... }:
          let
            key = config.clan.core.vars.generators.postgres-volume-key.files.key;
            secret = "postgres-volume-key";
          in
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

            # Never regenerate: even the off-node backups need this key.
            clan.core.vars.generators.postgres-volume-key = {
              files.key.secret = true;
              runtimeInputs = [ pkgs.openssl ];
              script = ''
                printf '%s' "$(openssl rand -hex 32)" > "$out/key"
              '';
            };

            systemd.services.postgres-volume-key = {
              description = "Load the Longhorn PostgreSQL encryption key";
              wantedBy = [ "multi-user.target" ];
              after = [ "k3s.service" ];
              wants = [ "k3s.service" ];
              path = [ config.services.k3s.package ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                Restart = "on-failure";
                RestartSec = 10;
              };
              script = ''
                set -euo pipefail
                export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
                k3s kubectl -n longhorn-system create secret generic ${secret} \
                  --from-literal=CRYPTO_KEY_PROVIDER=secret \
                  --from-file=CRYPTO_KEY_VALUE=${key.path} --dry-run=client -o json \
                  | k3s kubectl patch --local -f - --type=merge -p '{"immutable":true}' -o json \
                  | k3s kubectl apply --server-side -f -
              '';
            };

            services.k3s.manifests.postgres-storage.content = {
              apiVersion = "storage.k8s.io/v1";
              kind = "StorageClass";
              metadata.name = "postgres-encrypted";
              provisioner = "driver.longhorn.io";
              allowVolumeExpansion = true;
              reclaimPolicy = "Retain";
              parameters = {
                numberOfReplicas = "3";
                encrypted = "true";
                recurringJobSelector = builtins.toJSON [
                  {
                    name = "nightly-backup";
                    isGroup = false;
                  }
                ];
                "csi.storage.k8s.io/provisioner-secret-name" = secret;
                "csi.storage.k8s.io/provisioner-secret-namespace" = "longhorn-system";
                "csi.storage.k8s.io/node-publish-secret-name" = secret;
                "csi.storage.k8s.io/node-publish-secret-namespace" = "longhorn-system";
                "csi.storage.k8s.io/node-stage-secret-name" = secret;
                "csi.storage.k8s.io/node-stage-secret-namespace" = "longhorn-system";
                "csi.storage.k8s.io/node-expand-secret-name" = secret;
                "csi.storage.k8s.io/node-expand-secret-namespace" = "longhorn-system";
              };
            };
          };
      };
  };
}

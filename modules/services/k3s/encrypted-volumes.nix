# One independent Longhorn key per storage class. Keep existing manifest,
# generator and Secret names stable across upgrades and restores.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  volume =
    name:
    let
      secret = "${name}-volume-key";
      key = config.clan.core.vars.generators.${secret}.files.key;
    in
    {
      # Never regenerate: even the off-node backups need this key.
      clan.core.vars.generators.${secret} = {
        files.key.secret = true;
        runtimeInputs = [ pkgs.openssl ];
        script = ''
          value=$(openssl rand -hex 32)
          printf '%s' "$value" > "$out/key"
        '';
      };

      systemd.services.${secret} = {
        description = "Load the Longhorn ${name} encryption key";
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

      services.k3s.manifests."${name}-storage".content = {
        apiVersion = "storage.k8s.io/v1";
        kind = "StorageClass";
        metadata.name = "${name}-encrypted";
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
in
lib.mkMerge [
  (volume "postgres")
  (volume "azurite")
]

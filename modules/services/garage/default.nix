# kin/garage — Garage (S3-compatible object store) on lenny: the off-cluster
# backup target for Longhorn volume backups, k3s etcd and OpenBao snapshots.
# Single node, replication factor 1. Data lives on the 1 TB HDD (disko mounts /var/lib/garage).
#
# The RPC secret is a per-instance var. Each bucket has a separate S3 key
# from kin/secrets. A oneshot provisions the layout, buckets and keys on boot, so a
# rebuilt lenny converges without manual `garage` commands. Assigned to a single
# machine (lenny) via the instance in clan.nix.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/garage";
  manifest.description = "Single-node Garage S3 store used as the cluster backup target.";
  manifest.categories = [ "System" ];

  roles.default = {
    description = "Run a Garage S3 node (backup target) on this machine.";
    perInstance =
      { ... }:
      {
        nixosModule =
          {
            config,
            lib,
            pkgs,
            ...
          }:
          let
            garageSettings = {
              replication_factor = 1;
              metadata_dir = "/var/lib/garage/meta";
              data_dir = "/var/lib/garage/data";
              db_engine = "lmdb";

              rpc_bind_addr = "[::]:3901";
              rpc_public_addr = "127.0.0.1:3901";

              # Import key material over a root-only socket, never in CLI arguments.
              admin = {
                api_bind_addr = "/run/garage-admin/api.sock";
                admin_token_file = "/run/garage-admin/token";
              };

              s3_api = {
                s3_region = "garage";
                api_bind_addr = "[::]:3900";
                root_domain = ".s3.lenny.local";
              };
            };

            # The CLI needs the same config + RPC secret as the daemon to talk to it.
            configFile = (pkgs.formats.toml { }).generate "garage-cli.toml" garageSettings;

            rpcEnvPath = config.clan.core.vars.generators.garage-rpc-secret.files."env".path;
            buckets = {
              longhorn = "longhorn-backups";
              etcd = "etcd-snapshots";
              loki = "loki-chunks";
              openbao = "openbao-snapshots";
            };
          in
          {
            # RPC secret — consumed only by this node, so scoped to the instance.
            # EnvironmentFile form keeps the secret out of the world-readable
            # nix-store TOML config; systemd injects it at start.
            clan.core.vars.generators.garage-rpc-secret = {
              files."env".secret = true;
              runtimeInputs = [ pkgs.openssl ];
              script = ''
                printf 'GARAGE_RPC_SECRET=%s' "$(openssl rand -hex 32)" > "$out"/env
              '';
            };

            services.garage = {
              enable = true;
              package = pkgs.garage_2;
              environmentFile = rpcEnvPath;
              settings = garageSettings;
            };

            # /var/lib/garage is a disko mountpoint (the 1 TB HDD). The module
            # default DynamicUser=true makes systemd try to replace it with a
            # symlink into /var/lib/private, which fails with "Device or resource
            # busy" — run as root instead so the mountpoint can stay.
            systemd.services.garage = {
              serviceConfig = {
                DynamicUser = lib.mkForce false;
                RuntimeDirectory = "garage-admin";
                RuntimeDirectoryMode = "0700";
              };
              preStart = ''
                umask 077
                ${pkgs.openssl}/bin/openssl rand -hex 32 > /run/garage-admin/token
                printf 'Authorization: Bearer %s\n' "$(< /run/garage-admin/token)" > /run/garage-admin/auth
              '';
            };

            # S3 API for Longhorn / k3s on the other nodes.
            networking.firewall.allowedTCPPorts = [ 3900 ];

            systemd.services.garage-provision = {
              description = "Provision Garage layout, buckets and per-bucket keys";
              wantedBy = [ "multi-user.target" ];
              after = [ "garage.service" ];
              wants = [ "garage.service" ];
              path = [
                config.services.garage.package
                pkgs.curl
                pkgs.jq
              ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              script = ''
                set -euo pipefail
                export GARAGE_CONFIG_FILE=${configFile}
                set -a
                . ${rpcEnvPath}
                set +a

                until garage status >/dev/null 2>&1; do sleep 2; done

                node=$(garage node id -q | cut -d@ -f1)
                if ! garage layout show | grep -q "''${node:0:16}"; then
                  garage layout assign -z home -c 900G "$node"
                fi
                # `layout show` prints the exact version to apply when changes are
                # staged; no hint means nothing staged.
                version=$(garage layout show | sed -n 's/.*apply --version \([0-9]*\).*/\1/p' | tail -1)
                if [ -n "$version" ]; then
                  garage layout apply --version "$version"
                fi

                # A failed lookup must never recreate buckets and hide existing backups.
                buckets=$(garage bucket list)
                keys=$(garage key list)
                provision() {
                  local name=$1 bucket=$2 id=$3 secret=$4
                  if ! grep -qwF -- "$bucket" <<<"$buckets"; then
                    garage bucket create "$bucket" >/dev/null
                  fi
                  if ! grep -qwF -- "$name" <<<"$keys"; then
                    jq -n --arg name "$name" --rawfile accessKeyId "$id" --rawfile secretAccessKey "$secret" \
                      '{$name, $accessKeyId, $secretAccessKey}' \
                      | curl -fsS --unix-socket /run/garage-admin/api.sock -H @/run/garage-admin/auth \
                          --json @- http://localhost/v2/ImportKey -o /dev/null
                  fi
                  # Refuse a name collision before granting any permission.
                  test "$(garage key info "$name" | sed -n 's/^Key ID:[[:space:]]*//p')" = "$(< "$id")"
                  garage bucket allow "$bucket" --read --write --key "$name" >/dev/null
                }
                ${lib.concatStringsSep "\n" (
                  lib.mapAttrsToList (
                    name: bucket:
                    let
                      key = config.clan.core.vars.generators."garage-${name}-key".files;
                    in
                    "provision kin-${name} ${bucket} ${key."access-key-id".path} ${key."secret-access-key".path}"
                  ) buckets
                )}
              '';
            };
          };
      };
  };
}

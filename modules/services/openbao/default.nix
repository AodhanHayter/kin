# kin/openbao — OpenBao (open-source Vault fork) holding *app* secrets. Platform
# secrets (k3s token, backup keys, tailscale, ...) stay in clan vars: OpenBao
# runs inside the cluster, so it can't hold what the cluster needs to start.
#
# One replica, raft storage on a Longhorn PVC, reachable in-cluster only:
#   https://openbao.openbao.svc.cluster.local:8243 (CA: kin-internal/ca.crt)
#
# Unsealing: the static seal reads its key from a clan var at every start. LOSE
# THE KEY AND THE DATA + EVERY SNAPSHOT ARE UNREADABLE. Keep an offline copy of
#   clan vars get atlas openbao/unseal-key
# and never regenerate it (rotation needs previous_key, see the static seal docs).
#
# The `initialize` block runs once, on an empty volume; later edits to it have no
# effect on a live server. It leaves no root token. Admin access is the
# openbao-admin ServiceAccount, so cluster-admin == OpenBao admin. On atlas:
#   jwt=$(kubectl -n openbao create token openbao-admin)
#   kubectl -n openbao exec -it openbao-0 -- sh -c \
#     'BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role=admin jwt="$1") exec sh' sh "$jwt"
#   bao kv put secret/demo hello=world
#
# Backups: a CronJob saves a raft snapshot to Garage (s3://openbao-snapshots)
# every 6 hours and drops those older than 30 days. Take one now:
#   kubectl -n openbao create job --from=cronjob/openbao-snapshot snap-now
# Restore: with the SAME unseal key in place, copy a snapshot into the pod's
# /tmp, log in as admin (above) and run
#   bao operator raft snapshot restore -force /tmp/<file>.snapshot
# This replaces ALL current data, including policies and logins.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/openbao";
  manifest.description = "OpenBao secrets manager for in-cluster apps.";
  manifest.categories = [ "System" ];

  roles.default = {
    description = "Deploy OpenBao from this server.";
    perInstance =
      { ... }:
      {
        nixosModule =
          { config, pkgs, ... }:
          let
            namespace = "openbao";
            secretName = "openbao-unseal-key";
            s3SecretName = "openbao-snapshot-s3";
            unsealKey = config.clan.core.vars.generators.openbao.files."unseal-key".path;
            s3Key = config.clan.core.vars.generators.garage-openbao-key.files;
          in
          {
            clan.core.vars.generators.openbao = {
              files."unseal-key".secret = true;
              runtimeInputs = [ pkgs.openssl ];
              # 32 bytes as hex; the seal rejects a trailing newline.
              script = ''
                printf '%s' "$(openssl rand -hex 32)" > "$out"/unseal-key
              '';
            };

            services.k3s.manifests.openbao-certificate.content = {
              apiVersion = "cert-manager.io/v1";
              kind = "Certificate";
              metadata = {
                name = "openbao-server";
                inherit namespace;
              };
              spec = {
                secretName = "openbao-server";
                issuerRef = {
                  name = "kin-internal";
                  kind = "ClusterIssuer";
                };
                dnsNames = [ "openbao.openbao.svc.cluster.local" ];
                duration = "2160h";
                usages = [
                  "digital signature"
                  "server auth"
                ];
                privateKey.rotationPolicy = "Always";
              };
            };

            # One server. Only the ESO controller and local snapshot jobs need the API.
            services.k3s.manifests.openbao-ingress.content = {
              apiVersion = "networking.k8s.io/v1";
              kind = "NetworkPolicy";
              metadata = {
                name = "openbao-clients";
                inherit namespace;
              };
              spec = {
                podSelector.matchLabels = {
                  "app.kubernetes.io/instance" = "openbao";
                  component = "server";
                };
                policyTypes = [ "Ingress" ];
                ingress = [
                  {
                    from = [
                      {
                        namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "external-secrets";
                        podSelector.matchLabels."app.kubernetes.io/name" = "external-secrets";
                      }
                      {
                        podSelector.matchLabels = {
                          "app.kubernetes.io/instance" = "openbao";
                          "app.kubernetes.io/component" = "snapshot-agent";
                        };
                      }
                    ];
                    ports = [
                      {
                        protocol = "TCP";
                        port = 8243;
                      }
                    ];
                  }
                ];
              };
            };

            services.k3s.manifests.openbao.content = [
              {
                apiVersion = "v1";
                kind = "Namespace";
                metadata = {
                  name = namespace;
                  labels."kin.local/internal-tls" = "enabled";
                };
              }
              {
                apiVersion = "v1";
                kind = "ServiceAccount";
                metadata = {
                  name = "openbao-admin";
                  inherit namespace;
                };
              }
              {
                apiVersion = "helm.cattle.io/v1";
                kind = "HelmChart";
                metadata = {
                  name = "openbao";
                  namespace = "kube-system";
                };
                spec = {
                  repo = "https://openbao.github.io/openbao-helm";
                  chart = "openbao";
                  version = "0.30.9";
                  targetNamespace = namespace;
                  valuesContent = ''
                    injector:
                      enabled: false
                    server:
                      # Safe to restart on upgrade: the static seal unseals itself.
                      updateStrategyType: RollingUpdate
                      dataStorage:
                        size: 2Gi
                      service:
                        extraPorts:
                          - name: https-api
                            port: 8243
                            targetPort: 8243
                      volumes:
                        - name: server-tls
                          secret:
                            secretName: openbao-server
                            defaultMode: 288 # 0440
                        - name: unseal-key
                          secret:
                            secretName: ${secretName}
                      volumeMounts:
                        - name: server-tls
                          mountPath: /openbao/tls
                          readOnly: true
                        - name: unseal-key
                          mountPath: /openbao/unseal
                          readOnly: true
                      ha:
                        enabled: true
                        replicas: 1
                        apiAddr: https://openbao.openbao.svc.cluster.local:8243
                        # With one replica the budget is 0, which blocks node drains.
                        disruptionBudget:
                          enabled: false
                        raft:
                          enabled: true
                          setNodeId: true
                          config: |
                            ui = true

                            listener "tcp" {
                              tls_disable = 1
                              # Exec readiness probe and in-pod bao CLI only.
                              address = "127.0.0.1:8200"
                              cluster_address = "[::]:8201"
                            }

                            listener "tcp" {
                              address = "[::]:8243"
                              cluster_address = "[::]:8244"
                              tls_cert_file = "/openbao/tls/tls.crt"
                              tls_key_file = "/openbao/tls/tls.key"
                              tls_auto_reload = true
                            }

                            storage "raft" {
                              path = "/openbao/data"
                            }

                            service_registration "kubernetes" {}

                            seal "static" {
                              current_key_id = "1"
                              current_key = "file:///openbao/unseal/unseal-key"
                            }

                            initialize "bootstrap" {
                              request "enable-kv" {
                                operation = "update"
                                path = "sys/mounts/secret"
                                data = {
                                  type = "kv"
                                  options = { version = "2" }
                                }
                              }
                              request "admin-policy" {
                                operation = "update"
                                path = "sys/policies/acl/admin"
                                data = {
                                  policy = "path \"*\" { capabilities = [\"create\", \"read\", \"update\", \"patch\", \"delete\", \"list\", \"sudo\"] }"
                                }
                              }
                              request "enable-kubernetes-auth" {
                                operation = "update"
                                path = "sys/auth/kubernetes"
                                data = { type = "kubernetes" }
                              }
                              request "configure-kubernetes-auth" {
                                operation = "update"
                                path = "auth/kubernetes/config"
                                data = { kubernetes_host = "https://kubernetes.default.svc:443" }
                              }
                              request "admin-role" {
                                operation = "update"
                                path = "auth/kubernetes/role/admin"
                                data = {
                                  bound_service_account_names = ["openbao-admin"]
                                  bound_service_account_namespaces = ["${namespace}"]
                                  token_policies = ["admin"]
                                  token_ttl = "1h"
                                }
                              }
                              request "snapshot-policy" {
                                operation = "update"
                                path = "sys/policies/acl/snapshot"
                                data = {
                                  policy = "path \"sys/storage/raft/snapshot\" { capabilities = [\"read\"] }"
                                }
                              }
                              request "snapshot-role" {
                                operation = "update"
                                path = "auth/kubernetes/role/snapshot"
                                data = {
                                  bound_service_account_names = ["openbao-snapshot"]
                                  bound_service_account_namespaces = ["${namespace}"]
                                  token_policies = ["snapshot"]
                                  token_ttl = "10m"
                                }
                              }
                            }
                    snapshotAgent:
                      enabled: true
                      schedule: "23 */6 * * *"
                      s3CredentialsSecret: ${s3SecretName}
                      # Override the chart's HTTP envFrom value. Mount only the public CA.
                      extraEnvironmentVars:
                        BAO_ADDR: https://openbao.openbao.svc.cluster.local:8243
                        BAO_CACERT: /trust/ca.crt
                      extraVolumes:
                        - name: trust
                          configMap:
                            name: kin-internal
                      extraVolumeMounts:
                        - name: trust
                          mountPath: /trust
                          readOnly: true
                      config:
                        s3Host: 10.10.3.42:3900 # Garage on lenny
                        s3Bucket: openbao-snapshots
                        s3Uri: s3://openbao-snapshots/
                        s3ExpireDays: "30"
                        s3cmdExtraFlag: --no-ssl --region=garage
                  '';
                };
              }
            ];

            # Secrets can't live in the manifest (nix store is world-readable), so
            # sync them into k8s Secrets; the pods wait until those exist.
            systemd.services.openbao-secrets = {
              description = "Sync the OpenBao unseal key and Garage credentials into k8s";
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
                until k3s kubectl get --raw /readyz >/dev/null 2>&1; do sleep 5; done
                k3s kubectl create namespace ${namespace} --dry-run=client -o yaml \
                  | k3s kubectl apply -f -
                k3s kubectl -n ${namespace} create secret generic ${secretName} \
                  --from-file=unseal-key=${unsealKey} \
                  --dry-run=client -o yaml | k3s kubectl apply -f -
                k3s kubectl -n ${namespace} create secret generic ${s3SecretName} \
                  --from-file=AWS_ACCESS_KEY_ID=${s3Key."access-key-id".path} \
                  --from-file=AWS_SECRET_ACCESS_KEY=${s3Key."secret-access-key".path} \
                  --dry-run=client -o yaml | k3s kubectl apply -f -
              '';
            };
          };
      };
  };
}

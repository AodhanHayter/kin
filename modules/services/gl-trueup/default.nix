# kin/gl-trueup — HTS GL true-up web app (QBO vs Business Central; marimo)
# behind the Cloudflare Tunnel + Access. The app is deployed by Flux from the
# private FissioAI/hitech-data repo (deploy/k8s; its CI pins each new image).
# This module holds only the connection: namespace, what Flux may touch, the
# OpenBao store, and the repo's read-only deploy key.
#
# State lives on one Longhorn PVC mounted at /srv/data: the QBO/BC lake, mapping
# workbooks, report outputs, and tokens/ — the QBO realm IDs + refresh
# tokens. Intuit rotates refresh tokens on use, so they can't live in a
# secret store; the app writes the rotated token back to /srv/data/tokens itself.
#
# Static credentials live in OpenBao under secret/gl-trueup/ (env, ghcr,
# repo-key), read through OpenBao role + policy `gl-trueup`. Both were created
# by hand and are covered by the OpenBao snapshots.
#
# The clan vars below and the gl-trueup-secrets unit (Secrets gl-trueup-env,
# ghcr-pull) are the pre-Flux copies, kept for rollback; remove from 2027-01-06.
#
# Exposure (Cloudflare, personal account; created with the `cf` CLI, not
# managed here):
#   * tunnel kin-homelab ingress rule gl-trueup.fissio.com ->
#       http://gl-trueup.gl-trueup.svc.cluster.local:80 (before the catch-all;
#       `cf tunnels config update` replaces ALL rules, so get + edit + put)
#   * proxied CNAME gl-trueup.fissio.com -> <tunnel id>.cfargotunnel.com
#   * Access app "gl-trueup": One-time PIN only, inline Allow policy
#     "HTS accountants" (email list). Its definition + runbook live in
#     hitech-data (deploy/cloudflare-access.json, docs/gl-trueup.md › Deploy;
#     private repo, so emails stay out of here). marimo run has no auth of
#     its own: never route the hostname without this app.
#
# Seeding tokens / reconnecting QBO: see "Deploy" in hitech-data's
# docs/gl-trueup.md.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/gl-trueup";
  manifest.description = "Flux connection for the GL true-up web app.";
  manifest.categories = [ "Utility" ];

  roles.default = {
    description = "Connect Flux to the gl-trueup app repo from this server.";
    perInstance =
      { ... }:
      {
        nixosModule =
          { config, lib, ... }:
          let
            namespace = "gl-trueup";
            gen = config.clan.core.vars.generators.gl-trueup;
            ghcrToken = config.clan.core.vars.generators.ghcr-pull.files."token".path;
          in
          {
            # Named apart from the pre-Flux `gl-trueup` manifest. Never reuse that
            # name: k3s would delete everything it once applied that isn't in it.
            services.k3s.manifests.gl-trueup-flux.content = [
              {
                apiVersion = "v1";
                kind = "Namespace";
                metadata = {
                  name = namespace;
                  # The repo's manifests can't ask for privileged or host access.
                  labels."pod-security.kubernetes.io/enforce" = "restricted";
                  labels."kin.local/internal-tls" = "enabled";
                };
              }
              # What Flux may do for this repo: these kinds, in this namespace.
              # Not the built-in admin role, which can create Flux objects that
              # run as cluster-admin.
              {
                apiVersion = "v1";
                kind = "ServiceAccount";
                metadata = {
                  name = "flux-deployer";
                  inherit namespace;
                };
              }
              {
                apiVersion = "rbac.authorization.k8s.io/v1";
                kind = "Role";
                metadata = {
                  name = "flux-deployer";
                  inherit namespace;
                };
                rules =
                  map
                    (r: {
                      apiGroups = [ r.group ];
                      inherit (r) resources;
                      verbs = [
                        "get"
                        "list"
                        "watch"
                        "create"
                        "update"
                        "patch"
                        "delete"
                      ];
                    })
                    [
                      {
                        group = "";
                        resources = [
                          "services"
                          "persistentvolumeclaims"
                        ];
                      }
                      {
                        group = "apps";
                        resources = [ "deployments" ];
                      }
                      {
                        group = "external-secrets.io";
                        resources = [ "externalsecrets" ];
                      }
                    ]
                  # Read-only: Flux's health check follows a Deployment to its pods.
                  ++ [
                    {
                      apiGroups = [
                        ""
                        "apps"
                      ];
                      resources = [
                        "pods"
                        "replicasets"
                      ];
                      verbs = [
                        "get"
                        "list"
                        "watch"
                      ];
                    }
                  ];
              }
              {
                apiVersion = "rbac.authorization.k8s.io/v1";
                kind = "RoleBinding";
                metadata = {
                  name = "flux-deployer";
                  inherit namespace;
                };
                roleRef = {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "Role";
                  name = "flux-deployer";
                };
                subjects = [
                  {
                    kind = "ServiceAccount";
                    name = "flux-deployer";
                    inherit namespace;
                  }
                ];
              }
              # OpenBao role `gl-trueup`: read-only on secret/gl-trueup/*.
              {
                apiVersion = "v1";
                kind = "ServiceAccount";
                metadata = {
                  name = "openbao-reader";
                  inherit namespace;
                };
              }
              {
                apiVersion = "external-secrets.io/v1";
                kind = "SecretStore";
                metadata = {
                  name = "openbao";
                  inherit namespace;
                };
                spec.provider.vault = {
                  server = "https://openbao.openbao.svc.cluster.local:8243";
                  caProvider = {
                    type = "ConfigMap";
                    name = "kin-internal";
                    key = "ca.crt";
                  };
                  path = "secret";
                  version = "v2";
                  auth.kubernetes = {
                    mountPath = "kubernetes";
                    role = "gl-trueup";
                    serviceAccountRef.name = "openbao-reader";
                  };
                };
              }
              {
                apiVersion = "external-secrets.io/v1";
                kind = "ExternalSecret";
                metadata = {
                  name = "ghcr";
                  inherit namespace;
                };
                spec = {
                  refreshInterval = "1h";
                  secretStoreRef = {
                    kind = "SecretStore";
                    name = "openbao";
                  };
                  target = {
                    name = "ghcr";
                    template = {
                      type = "kubernetes.io/dockerconfigjson";
                      data.".dockerconfigjson" = "{{ .dockerconfigjson }}";
                    };
                  };
                  dataFrom = [ { extract.key = "gl-trueup/ghcr"; } ];
                };
              }
              # Read-only deploy key on FissioAI/hitech-data.
              {
                apiVersion = "external-secrets.io/v1";
                kind = "ExternalSecret";
                metadata = {
                  name = "repo-key";
                  inherit namespace;
                };
                spec = {
                  refreshInterval = "1h";
                  secretStoreRef = {
                    kind = "SecretStore";
                    name = "openbao";
                  };
                  target = {
                    name = "repo-key";
                    template.data = {
                      identity = "{{ .identity }}";
                      # https://api.github.com/meta
                      known_hosts = "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
                    };
                  };
                  dataFrom = [ { extract.key = "gl-trueup/repo-key"; } ];
                };
              }
              {
                apiVersion = "source.toolkit.fluxcd.io/v1";
                kind = "GitRepository";
                metadata = {
                  name = "gl-trueup";
                  inherit namespace;
                };
                spec = {
                  url = "ssh://git@github.com/FissioAI/hitech-data";
                  ref.branch = "master";
                  interval = "1m";
                  secretRef.name = "repo-key";
                };
              }
              {
                apiVersion = "kustomize.toolkit.fluxcd.io/v1";
                kind = "Kustomization";
                metadata = {
                  name = "gl-trueup";
                  inherit namespace;
                };
                spec = {
                  serviceAccountName = "flux-deployer";
                  sourceRef = {
                    kind = "GitRepository";
                    name = "gl-trueup";
                  };
                  path = "./deploy/k8s";
                  targetNamespace = namespace;
                  prune = true;
                  wait = true;
                  timeout = "5m";
                  interval = "10m";
                };
              }
            ];

            # Name kept from the old fissio/data-commons modules so atlas' var carries over.
            clan.core.vars.generators.ghcr-pull = {
              prompts.token = {
                description = "GitHub classic PAT `kin-ghcr-pull` (read:packages) for ghcr.io pulls";
                type = "hidden";
                persist = true;
              };
            };

            clan.core.vars.generators.gl-trueup = {
              prompts =
                lib.genAttrs
                  [
                    "QBO_CLIENT_ID"
                    "QBO_CLIENT_SECRET"
                    "BC_TENANT_ID"
                    "BC_CLIENT_ID"
                    "BC_CLIENT_SECRET"
                  ]
                  (name: {
                    description = "gl-trueup ${name} (secretspec: hitech-data production)";
                    type = "hidden";
                    persist = true;
                  });
            };

            # Secrets reach k8s via kubectl at activation, never via manifests
            systemd.services.gl-trueup-secrets = {
              description = "Sync gl-trueup credentials + GHCR pull secret into k8s";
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
                k3s kubectl create namespace ${namespace} --dry-run=client -o yaml | k3s kubectl apply -f -
                k3s kubectl -n ${namespace} create secret generic gl-trueup-env \
                  ${
                    lib.concatMapStringsSep " " (n: "--from-literal=${n}=\"$(cat ${gen.files.${n}.path})\"") (
                      builtins.attrNames gen.prompts
                    )
                  } \
                  --dry-run=client -o yaml | k3s kubectl apply -f -
                k3s kubectl -n ${namespace} create secret docker-registry ghcr-pull \
                  --docker-server=ghcr.io --docker-username=aodhanhayter \
                  --docker-password="$(cat ${ghcrToken})" \
                  --dry-run=client -o yaml | k3s kubectl apply -f -
              '';
            };
          };
      };
  };
}

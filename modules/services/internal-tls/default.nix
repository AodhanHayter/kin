# Private HTTPS for Kubernetes Services. See docs/internal-tls.md for the client
# trust bundle, the issuance policy and the CA rollover procedure.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/internal-tls";
  manifest.description = "Issue and distribute trust for internal Kubernetes service certificates.";
  manifest.categories = [ "Network" ];

  roles.default = {
    description = "Manage the internal CA from the k3s server.";
    perInstance =
      { ... }:
      {
        nixosModule =
          { config, pkgs, ... }:
          let
            ca = config.clan.core.vars.generators.internal-ca.files;
            issuer = "kin-internal";
            namespace = "cert-manager";
            optIn.matchLabels."kin.local/internal-tls" = "enabled";
            chart = name: version: targetNamespace: values: {
              apiVersion = "helm.cattle.io/v1";
              kind = "HelmChart";
              metadata = {
                inherit name;
                namespace = "kube-system";
              };
              spec = {
                inherit version targetNamespace;
                chart = name;
                repo = "https://charts.jetstack.io";
                valuesContent = builtins.toJSON values;
              };
            };
          in
          {
            # A cluster rebuild must not create a different trust anchor.
            clan.core.vars.generators.internal-ca = {
              files."ca.key".secret = true;
              files."ca.crt".secret = false;
              runtimeInputs = [ pkgs.openssl ];
              script = ''
                openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
                  -keyout "$out/ca.key" -out "$out/ca.crt" -days 3650 -sha256 \
                  -subj '/CN=kin internal services CA' \
                  -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
                  -addext 'keyUsage=critical,keyCertSign,cRLSign' \
                  -addext 'nameConstraints=critical,permitted;DNS:.svc.cluster.local'
              '';
            };

            systemd.services.internal-ca = {
              description = "Sync the internal signing key to cert-manager";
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
                until k3s kubectl get namespace ${namespace} >/dev/null 2>&1; do sleep 5; done
                k3s kubectl -n ${namespace} create secret tls ${issuer} \
                  --key=${ca."ca.key".path} --cert=${ca."ca.crt".path} --dry-run=client -o yaml \
                  | k3s kubectl apply --server-side -f -
              '';
            };

            services.k3s.manifests = {
              internal-tls.content = [
                {
                  apiVersion = "v1";
                  kind = "Namespace";
                  metadata.name = namespace;
                }
                {
                  apiVersion = "v1";
                  kind = "Namespace";
                  metadata.name = "trust-manager";
                }
                (chart "cert-manager" "v1.22.0" namespace {
                  crds.enabled = true;
                  global.rbac.aggregateClusterRoles = false;
                  disableAutoApproval = true;
                })
                (chart "cert-manager-approver-policy" "v0.29.0" namespace { })
                (chart "trust-manager" "v0.26.0" "trust-manager" {
                  # Keep trust-manager's source Secret access away from the CA key.
                  app.trust.namespace = "trust-manager";
                  app.webhook.tls.approverPolicy.enabled = true;
                  defaultPackage.enabled = false;
                })
              ];

              # k3s retries these separately until each chart's CRDs and webhook exist.
              internal-issuer.content = {
                apiVersion = "cert-manager.io/v1";
                kind = "ClusterIssuer";
                metadata.name = issuer;
                spec.ca.secretName = issuer;
              };
              internal-approval.content = [
                {
                  apiVersion = "policy.cert-manager.io/v1alpha1";
                  kind = "CertificateRequestPolicy";
                  metadata.name = issuer;
                  spec = {
                    selector = {
                      namespace = optIn;
                      issuerRef = {
                        name = issuer;
                        kind = "ClusterIssuer";
                        group = "cert-manager.io";
                      };
                    };
                    allowed = {
                      dnsNames = {
                        required = true;
                        validations = [
                          {
                            rule = "self.matches('^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.]' + cr.namespace + '[.]svc[.]cluster[.]local$')";
                            message = "Use <service>.<request namespace>.svc.cluster.local";
                          }
                        ];
                      };
                      usages = [
                        "digital signature"
                        "key encipherment"
                        "server auth"
                      ];
                    };
                    constraints.maxDuration = "2160h";
                  };
                }
                {
                  apiVersion = "rbac.authorization.k8s.io/v1";
                  kind = "ClusterRole";
                  metadata.name = issuer;
                  rules = [
                    {
                      apiGroups = [ "policy.cert-manager.io" ];
                      resources = [ "certificaterequestpolicies" ];
                      resourceNames = [ issuer ];
                      verbs = [ "use" ];
                    }
                  ];
                }
                {
                  apiVersion = "rbac.authorization.k8s.io/v1";
                  kind = "ClusterRoleBinding";
                  metadata.name = issuer;
                  roleRef = {
                    apiGroup = "rbac.authorization.k8s.io";
                    kind = "ClusterRole";
                    name = issuer;
                  };
                  subjects = [
                    {
                      kind = "ServiceAccount";
                      name = "cert-manager";
                      inherit namespace;
                    }
                  ];
                }
              ];
              internal-trust.content = {
                apiVersion = "trust.cert-manager.io/v1alpha1";
                kind = "Bundle";
                metadata.name = issuer;
                spec = {
                  sources = [ { inLine = ca."ca.crt".value; } ];
                  target = {
                    namespaceSelector = optIn;
                    configMap.key = "ca.crt";
                  };
                };
              };
            };
          };
      };
  };
}

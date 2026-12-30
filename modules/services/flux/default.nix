# kin/flux — Flux controllers, deployed into k3s. Flux syncs *workloads* from
# app repos the way comin syncs *machines* from this one: it polls a source and
# applies the manifests it finds there.
#
# This installs only the machinery; it deploys no apps by itself. Each app needs
# a source (GitRepository / OCIRepository) and a Flux Kustomization.
#
# The manifests are embedded in the fluxcd CLI, so the Flux version follows
# nixpkgs. Only two controllers run:
#   source-controller    — fetches repos and artifacts
#   kustomize-controller — applies them, corrects drift, prunes
#
# Removing this service does NOT uninstall Flux (k3s keeps resources when a
# manifest file disappears); run `flux uninstall` on atlas.
{ ... }:
{
  _class = "clan.service";
  manifest.name = "kin/flux";
  manifest.description = "Flux GitOps controllers, deployed into k3s.";
  manifest.categories = [ "System" ];

  roles.default = {
    description = "Deploy the Flux controllers from this server.";
    perInstance =
      { ... }:
      {
        nixosModule =
          { pkgs, ... }:
          {
            # `flux` CLI for root, same version as the controllers.
            environment.systemPackages = [ pkgs.fluxcd ];

            services.k3s.manifests.flux.source =
              pkgs.runCommand "flux-${pkgs.fluxcd.version}.yaml" { nativeBuildInputs = [ pkgs.fluxcd ]; }
                ''
                  flux install --components=source-controller,kustomize-controller --export > $out
                '';
          };
      };
  };
}

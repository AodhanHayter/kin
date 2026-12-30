{ pkgs, inputs, ... }:

{
  # https://devenv.sh/packages/
  packages = [
    # Use the host's Nix. Clan's bundled Nix warns about Determinate settings.
    (inputs.clan-core.packages.${pkgs.stdenv.system}.clan-cli.override (prev: {
      includedRuntimeDeps = pkgs.lib.remove "nix" prev.includedRuntimeDeps;
    }))
    pkgs.git
    # Drive the cluster from the Mac (kubeconfig: ~/.kube/config -> atlas).
    pkgs.kubectl
    pkgs.kubernetes-helm
    pkgs.k9s
    pkgs.python3 # tests/*.py
    pkgs.openssl # tests/internal-tls.py
  ];

  # https://devenv.sh/basics/
  enterShell = ''
    echo "kin devenv — clan CLI ready (try: clan machines list)"
  '';

  git-hooks.hooks = {
    shellcheck.enable = true;
    nixfmt.enable = true;
  };
}

_: {
  perSystem = {
    pkgs,
    lib,
    ...
  }: {
    devShells = {
      default = pkgs.mkShell {
        packages =
          [pkgs.alejandra pkgs.nix-update pkgs.ruff pkgs.shellcheck pkgs.gitleaks pkgs.fish]
          ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [pkgs.nh];
      };
    };
  };
}

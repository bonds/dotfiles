_: {
  perSystem = {
    pkgs,
    lib,
    ...
  }: {
    devShells = {
      default = pkgs.mkShell {
        packages =
          [pkgs.alejandra pkgs.nix-update pkgs.ruff]
          ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [pkgs.nh];
      };
    };
  };
}

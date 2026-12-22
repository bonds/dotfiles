{
  pkgs,
  lib,
  ...
}: {
  environment.systemPackages = with pkgs;
    [
      alejandra # nix code formatter
      ast-grep # AST-aware code search and rewrite (for oh-my-openagent)
      (pkgs.writeShellScriptBin "ast" "exec ${pkgs.ast-grep}/bin/ast-grep \"$@\"") # ast alias for oh-my-openagent
      (pkgs.callPackage ../../pkgs/swival {}) # coding agent for local/small models (swival.dev)
      (pkgs.callPackage ../../pkgs/dsh {}) # DeepSeek Harness (dsh) — DeepSeek's agent harness
      atuin # synced shell history database
      deadnix # find dead Nix code (unused lets, args, etc.)
      gh # GitHub CLI
      gitleaks # staged secret scan in the git pre-commit hook (avoids nix develop per commit)
      helix # modal text editor (vim-like)
      nil # Nix language server
      ripgrep # fast grep for searching code
      rlwrap # readline wrapper for interactive programs
      statix # Nix linting (antipatterns & suggestions)
      starship # customizable cross-shell prompt
      tokei # fast code line and language counter
    ]
    ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
      cabal-install # Haskell build tool and package manager
      ghc # Glasgow Haskell Compiler
      idris2 # functional language with dependent types
    ];
}

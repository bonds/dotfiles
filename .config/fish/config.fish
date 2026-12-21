# Config split into ~/.config/fish/conf.d/*.fish:
#   00-paths.fish      - environment variables and PATH
#   05-editor.fish     - EDITOR selection
#   10-aliases.fish    - aliases
#   20-ssh.fish        - SSH_AUTH_SOCK
#   25-gcloud.fish     - GOOGLE_APPLICATION_CREDENTIALS (ADC)
#   30-interactive.fish - starship, atuin, auto-tmux, fzf opts
#   35-nix-github-token.fish - NIX_CONFIG GitHub access token (gh)
#   36-gh-public-token.fish - gh-public wrapper (Keychain public_repo token)
#   40-lm-studio.fish  - LM Studio CLI PATH
#   fzf.fish           - fzf key bindings (fzf.fish plugin)
#
# Custom functions are autoloaded from ~/.config/fish/functions/*.fish
# (ls, e, tree, ping, nr, hr, age, etc.).

# fastfetch — Apple logo image via the kitty graphics protocol.
#
# accismus-only: this module is imported solely by the accismus home-manager
# block (hosts/accismus/configuration.nix), so it needs no `enable` option —
# the same shape as crush.nix and pi.nix. The PNG is rendered from the system
# `apple.logo` SF Symbol (white, transparent background) and the config uses
# logo type "kitty", which works in both Ghostty and kitty. `kitty-direct` /
# `kitty-icat` are kitty-only and deliberately avoided.
#
# Regenerate the checked-in apple.png on macOS from the dotfiles checkout:
#   swift .config/nix/modules/home/fastfetch/make-apple-logo.swift \
#     .config/nix/modules/home/fastfetch/apple.png
_: {
  home.file.".config/fastfetch/config.jsonc".source = ./fastfetch/config.jsonc;
  home.file.".config/fastfetch/apple.png".source = ./fastfetch/apple.png;
}

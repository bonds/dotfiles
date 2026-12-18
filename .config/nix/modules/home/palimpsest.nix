{pkgs, ...}: {
  # Palimpsest — native macOS AI harness (SwiftUI + AppKit, local repo
  # ~/src/bonds/palimpsest). Built from the locked `palimpsest` flake input by
  # pkgs/palimpsest; home.packages so the signed Nix Apps.app stages it into
  # ~/Applications/Home Manager Apps for Spotlight/Dock. The bundle's launcher
  # starts PalEngine on /tmp/palimpsest.sock (reusing one already running) and
  # attaches with the agenix DeepInfra key, so a normal launch is a live
  # session, not demo mode. Dev loop stays `make live` in the checkout; after
  # committing there, `nix flake update palimpsest && nr` refreshes the app.
  home.packages = [pkgs.palimpsest];
}

# Signed .app wrapper for the nix-managed Syncthing launchd agent.  TCC and
# Background Task Management see "Syncthing" with the Syncthing icon and a
# stable identifier-based requirement instead of /nix/store/...-bash or /bin/sh.
{
  lib,
  mkDarwinPackage,
}:
import ../../lib/mkLauncherApp.nix {
  inherit lib mkDarwinPackage;
  name = "Syncthing";
  bundleId = "org.ggr.syncthing";
  displayName = "Syncthing";
  icon = ../../modules/overlays/syncthing-icon.icns;
  description = "Syncthing background service (nix-managed)";
}

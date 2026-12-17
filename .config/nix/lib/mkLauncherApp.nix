# Build a signed macOS .app bundle whose binary is pkgs/launcher's fork/exec
# launcher.  Used for nix-darwin / home-manager launchd jobs so that TCC and
# Background Task Management (Login Items) see a stable app identity — name,
# icon, and an identifier-based designated requirement that survives rebuilds —
# instead of /bin/sh or /bin/bash.
{
  mkDarwinPackage,
  lib,
  name,
  bundleId,
  # Login Items labels legacy daemons by the executable's basename, so keep the
  # human-readable display name (spaces included) as the executable filename.
  execName ? name,
  displayName ? name,
  version ? "1.0",
  icon ? null,
  description ? "${displayName} background service",
}:
mkDarwinPackage {
  pname = lib.toLower (lib.replaceStrings [" "] ["-"] name);
  inherit version;
  src = ../pkgs/launcher;

  installPhase = ''
    runHook preInstall

    APP="$out/Applications/${name}.app"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

    # Compile against the host Xcode toolchain/SDK, same pattern as
    # pkgs/photokit-export and pkgs/raven-desktop (xcrun's sandbox-exec fails
    # inside the nix sandbox).
    TOOLCHAIN="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain"
    SDKROOT="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
    [ -d "$SDKROOT" ] || SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path 2>/dev/null)"
    "$TOOLCHAIN/usr/bin/clang" -isysroot "$SDKROOT" -O2 \
      -o "$APP/Contents/MacOS/${execName}" "$src/launcher.c"
    ${lib.optionalString (icon != null) ''
      cp "${icon}" "$APP/Contents/Resources/icon.icns"
    ''}

    cat > "$APP/Contents/Info.plist" <<PLIST
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>CFBundleDisplayName</key><string>${displayName}</string>
      <key>CFBundleExecutable</key><string>${execName}</string>
      <key>CFBundleIdentifier</key><string>${bundleId}</string>
      <key>CFBundleName</key><string>${displayName}</string>
      ${lib.optionalString (icon != null) ''
      <key>CFBundleIconFile</key><string>icon.icns</string>
    ''}
      <key>CFBundleShortVersionString</key><string>${version}</string>
      <key>CFBundleVersion</key><string>${version}</string>
      <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
      <key>CFBundlePackageType</key><string>APPL</string>
      <key>LSBackgroundOnly</key><true/>
      <key>LSUIElement</key><true/>
      <key>NSHighResolutionCapable</key><true/>
    </dict>
    </plist>
    PLIST

    # Ad-hoc sign with an explicit identifier-based designated requirement, so
    # the TCC grant / Background Task Management identity survives nix store
    # path changes and binary rebuilds.  See
    # docs/learnings/2026-11-18-adhoc-signature-keys-tcc-grant-to-cdhash.md
    /usr/bin/codesign -s - -f --identifier "${bundleId}" \
      -r '=designated => identifier "${bundleId}"' \
      "$APP"

    REQ="$(/usr/bin/codesign -d -r- "$APP" 2>&1 || true)"
    case "$REQ" in
      *'identifier "${bundleId}"'*) ;;
      *)
        echo "${name}: designated requirement is not identifier-based: $REQ" >&2
        exit 1
        ;;
    esac

    runHook postInstall
  '';

  meta = {
    inherit description;
    homepage = "https://github.com/bonds/dotfiles";
    license = lib.licenses.mit;
    platforms = ["aarch64-darwin"];
  };
}

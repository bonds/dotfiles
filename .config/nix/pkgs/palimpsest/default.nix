{
  lib,
  mkDarwinPackage,
  src,
}: let
  version = "0.1.0";
  bundleId = "dev.bonds.palimpsest";
in
  # Palimpsest — native macOS AI harness (SwiftUI + AppKit, SwiftPM, zero
  # external dependencies). Source is the local repo ~/src/bonds/palimpsest
  # exposed as the `palimpsest` flake input (git+file, locked to a commit):
  # bump with `nix flake update palimpsest` or `nr --update` after committing
  # there. Development still runs straight from the checkout with `make live`.
  #
  # Compiled module-by-module with Xcode's swiftc directly, the same pattern
  # as pkgs/raven-desktop and pkgs/photokit-export (SwiftPM shells out to
  # xcrun, which fails inside the build). The app icon is generated from the
  # repo's own PalIcon renderer, so it tracks the source mark automatically.
  mkDarwinPackage rec {
    pname = "palimpsest";
    inherit version src;

    installPhase = ''
      runHook preInstall

      TOOLCHAIN="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain"
      SWIFTC="$TOOLCHAIN/usr/bin/swiftc"
      RESDIR="$TOOLCHAIN/usr/lib/swift"
      SDKROOT="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
      [ -d "$SDKROOT" ] || SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path 2>/dev/null)"

      WORKDIR="$TMPDIR/palimpsest-build"
      OBJ="$WORKDIR/obj"
      mkdir -p "$OBJ" "$WORKDIR/mc"

      # Swift macros (@Observable, @State) are expanded by swift-plugin-server;
      # it dies with "malformed response" when HOME is nix's /homeless-shelter.
      export HOME="$WORKDIR/home"
      mkdir -p "$HOME"

      APP="$out/Applications/Palimpsest.app"
      mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

      common=(
        -sdk "$SDKROOT" -resource-dir "$RESDIR"
        -module-cache-path "$WORKDIR/mc"
        -O -whole-module-optimization -swift-version 6
        -target arm64-apple-macos15.0
        # Swift macros (@Observable, @State) spawn swift-plugin-server
        # through sandbox-exec, which cannot nest inside the nix build's own
        # sandbox ("sandbox_apply: Operation not permitted").
        -disable-sandbox
      )

      build_module() {
        local name="$1"
        shift
        "$SWIFTC" "''${common[@]}" -parse-as-library -module-name "$name" -I "$OBJ" \
          -emit-module -emit-module-path "$OBJ/$name.swiftmodule" \
          -c -o "$OBJ/$name.o" "$@"
      }

      build_module PalProtocol "$src"/Sources/PalProtocol/*.swift
      build_module PalCore "$src"/Sources/PalCore/*.swift
      build_module PalUI "$src"/Sources/PalUI/*.swift

      build_module PalApp "$src"/Sources/PalApp/PalApp.swift
      "$SWIFTC" "''${common[@]}" -o "$APP/Contents/MacOS/PalApp" \
        "$OBJ/PalApp.o" "$OBJ/PalUI.o" "$OBJ/PalCore.o" "$OBJ/PalProtocol.o"

      build_module PalEngine "$src"/Sources/PalEngine/main.swift
      "$SWIFTC" "''${common[@]}" -o "$APP/Contents/MacOS/PalEngine" \
        "$OBJ/PalEngine.o" "$OBJ/PalCore.o" "$OBJ/PalProtocol.o"

      # PalIcon has top-level code (no @main), so it compiles without
      # -parse-as-library. Render the 1024 px icon, then build the .icns.
      "$SWIFTC" "''${common[@]}" -module-name PalIcon -I "$OBJ" \
        -c -o "$OBJ/PalIcon.o" "$src"/Sources/PalIcon/main.swift
      "$SWIFTC" "''${common[@]}" -o "$OBJ/PalIcon" \
        "$OBJ/PalIcon.o" "$OBJ/PalUI.o" "$OBJ/PalCore.o" "$OBJ/PalProtocol.o"
      "$OBJ/PalIcon" "$WORKDIR/icon-1024.png"

      ICONSET="$WORKDIR/Palimpsest.iconset"
      mkdir -p "$ICONSET"
      sizes=(16 32 32 64 128 256 256 512 512 1024)
      names=(icon_16x16 icon_16x16@2x icon_32x32 icon_32x32@2x icon_128x128 icon_128x128@2x icon_256x256 icon_256x256@2x icon_512x512 icon_512x512@2x)
      for i in "''${!sizes[@]}"; do
        /usr/bin/sips -z "''${sizes[$i]}" "''${sizes[$i]}" "$WORKDIR/icon-1024.png" \
          --out "$ICONSET/''${names[$i]}.png" >/dev/null
      done
      /usr/bin/iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Palimpsest.icns"

      cp "${./launch.sh}" "$APP/Contents/MacOS/Palimpsest"
      # cp from the store leaves it 444; codesign needs it writable to seal it.
      chmod 755 "$APP/Contents/MacOS/Palimpsest"

      cat > "$APP/Contents/Info.plist" <<PLIST
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>CFBundleExecutable</key>
        <string>Palimpsest</string>
        <key>CFBundleIdentifier</key>
        <string>${bundleId}</string>
        <key>CFBundleName</key>
        <string>Palimpsest</string>
        <key>CFBundleDisplayName</key>
        <string>Palimpsest</string>
        <key>CFBundlePackageType</key>
        <string>APPL</string>
        <key>CFBundleIconFile</key>
        <string>Palimpsest</string>
        <key>CFBundleShortVersionString</key>
        <string>${version}</string>
        <key>CFBundleVersion</key>
        <string>1</string>
        <key>LSMinimumSystemVersion</key>
        <string>15.0</string>
        <key>LSApplicationCategoryType</key>
        <string>public.app-category.developer-tools</string>
        <key>NSHighResolutionCapable</key>
        <true/>
        <key>NSPrincipalClass</key>
        <string>NSApplication</string>
        <key>CFBundleURLTypes</key>
        <array>
          <dict>
            <key>CFBundleURLName</key>
            <string>dev.bonds.palimpsest.debug</string>
            <key>CFBundleURLSchemes</key>
            <array>
              <string>palimpsest</string>
            </array>
          </dict>
        </array>
      </dict>
      </plist>
      PLIST

      # Ad-hoc sign with an explicit identifier-based designated requirement,
      # so macOS permissions (TCC / Automation) survive store-path changes
      # and rebuilds. See docs/learnings/2026-11-18-adhoc-signature-keys-tcc-grant-to-cdhash.md.
      for bin in PalApp PalEngine; do
        /usr/bin/codesign -s - -f --identifier "${bundleId}" "$APP/Contents/MacOS/$bin" \
          || { echo "palimpsest: codesign failed for $bin" >&2; exit 1; }
      done
      /usr/bin/codesign -s - -f --identifier "${bundleId}" \
        -r '=designated => identifier "${bundleId}"' \
        "$APP" \
        || { echo "palimpsest: codesign failed for bundle" >&2; exit 1; }

      REQ="$(/usr/bin/codesign -d -r- "$APP" 2>&1 || true)"
      case "$REQ" in
        *'identifier "${bundleId}"'*) ;;
        *)
          echo "palimpsest: designated requirement is not identifier-based: $REQ" >&2
          exit 1
          ;;
      esac

      runHook postInstall
    '';

    meta = {
      description = "Palimpsest — native macOS AI harness that shows its work";
      homepage = "https://github.com/bonds/palimpsest";
      license = lib.licenses.mit;
      platforms = ["aarch64-darwin"];
    };
  }

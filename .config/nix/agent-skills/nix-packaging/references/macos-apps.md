# Prebuilt macOS apps and signatures

Hard-won lessons from packaging GUI/CLI tools into this flake (raven, orca, DaisyDisk overlays).

### A. Prebuilt macOS .app from a DMG

- **Extract DMGs with `undmg`, not `7zz`.** 7zz drops the per-file `com.apple.cs.*` xattrs carrying the vendor's sealed-resource signature, forcing an ad-hoc re-sign — and on Sequoia `spctl` *assesses* ad-hoc-signed bundles as rejected even when `codesign --verify` passes (note: `spctl` rejection ≠ won't launch — see §B.1). `undmg` preserves the original notarized Developer ID signature so no re-sign is needed. (Exception: the neo-code overlay deliberately 7zz-extracts + ad-hoc re-signs an upstream fork that has no usable Developer ID signature.)
- **When an app won't launch ("damaged and can't be opened"), run `spctl -a -vvv -t exec <app>` FIRST.** `codesign --verify` passing is NOT sufficient — Gatekeeper requires a notarized Developer ID trust anchor. Don't chase quarantine/xattrs before checking spctl.

### B. Where the .app lives + the icon / signature mechanism

- **GUI apps live in `home.packages`** (`home.packages = [ pkgs.<app> ];`), which Home Manager copies to `$HOME/Applications/Home Manager Apps/<App>.app` — a stable, user-owned, Spotlight-indexed path. This is the accepted, corrected arrangement (the earlier blanket "never in `environment.systemPackages`" rule is relaxed). It avoids nix-darwin's system stager, which stages apps to `/Applications/Nix Apps` and re-registers them with LaunchServices on every activation; stale registrations accumulate (old/GC'd `/nix/store` paths, dead volumes) and `open -a <name>` resolves the name across ALL registrations — landing on a rejected or nonexistent bundle → "damaged". Precedent: `modules/home/photo-export.nix`, `modules/home/orca.nix`, `modules/home/macos-apps.nix` (daisydisk, ghosttile, osaurus, openfang-desktop, zen-browser), `modules/home/hermes-desktop-app.nix`. Zen is unified across accismus + metanoia on the local `modules/overlays/zen-browser` overlay (darwin .dmg / linux tarball); see the overlay's `update.sh` and `sources.json`.
- **Exception — Secretive must be a real copy in `/Applications`.** Secretive
  (Secure Enclave SSH agent) refuses to run from `$HOME/Applications/Home Manager
  Apps` or the `/nix/store` path it resolves to (upstream #810 / #77 — its
  `SecretAgent` login-item helper fails to start elsewhere), so it is
  deliberately **NOT** in `home.packages`. Its package is the local
  `modules/overlays/secretive` overlay (tracking the latest GitHub release via
  `update.sh` and `nr --update`); the signed `Nix Apps.app` sync agent
  (`org.nixos.nix-apps` in `modules/darwin-apps.nix`) copies
  `${pkgs.secretive}/Applications/Secretive.app` to
  `/Applications/Secretive.app` when the pinned store path changes, then
  `lsregister -f`s it. Don't move it back into `home.packages` — that would
  leave a second, launchable copy for Spotlight / `open -a Secretive` to pick
  by mistake.
- **Custom-icon mechanism: `FinderInfo` xattr (and/or baking).** The durable, signature-safe way to display a custom icon is to apply it to the Home Manager copy with an `osascript` `NSWorkspace setIcon:forFile:options:2` call, which writes the `FinderInfo` xattr (`home.activation.zenIcon` / `home.activation.osaurusIcon` in `modules/home/macos-apps.nix`) — it is independent of the bundle and does not affect the code signature. Baking a `.icns` into the bundle (`Contents/Resources/firefox.icns`) is an optional second step, but it *rewrites* the bundle: fine only for an ad-hoc-signed/notarized-free bundle, NEVER for one with a Developer ID signature you want to keep (see the CRITICAL GOTCHA below). Zen no longer bakes — its icon is **FinderInfo-only** so the bundle stays pristine; macOS may prefer the bundle's own `Assets.car`, which is exactly why the xattr (the stronger display override) is what actually shows.
- **CRITICAL GOTCHA — baking into a Developer-ID-signed bundle breaks the seal.** Rewriting a bundle that carries a Developer ID signature + hardened runtime invalidates its code signature; Gatekeeper then kills the app with "a sealed resource is missing or invalid" (verified: `codesign -dvvv` shows `flags=0x10000(runtime)` on the broken build). A broken seal alone is fatal.
  - **Historic fix (superseded for Zen): ad-hoc re-sign** (`codesign --force --deep --sign -`) as the last install step. It drops the hardened-runtime flag (`0x10000(runtime)` → `0x2(adhoc)`), so `amfid` permits the app. **Do NOT re-sign with `--options runtime`** — adding the hardened-runtime flag back makes it fail again. This remains the adopted approach for overlays that *must* rewrite a bundle (Hermes, opencode-desktop). **Zen no longer needs it** because it no longer rewrites the bundle at all (§B.1).
  - **Notarized-app exception (osaurus):** a *notarized* bundle cannot be re-signed and must never have its icon baked — rewriting `Contents` invalidates its signature and Gatekeeper rejects it (and on Sequoia `spctl` rejects ad-hoc bundles outright). Its icon is applied **only** via the `FinderInfo` xattr, never baked.
  - **Better fix — don't rewrite the bundle at all.** Where a feature can be delivered outside the bundle, do that and keep the original signature. Zen does exactly this: policies via macOS managed preferences and the icon via the `FinderInfo` xattr, so the bundle is a pristine `undmg` extraction and Mozilla's Developer ID + hardened runtime survive untouched (§B.1).
- **Cleanup when a stale registration already exists:** `sudo rm -rf "/Applications/Nix Apps/<App>.app"`, then `lsregister -u <stale /nix/store path or dead /Volumes path>`, then `killall Finder`. `lsregister -u` alone is temporary — the next activation re-registers it, which is why the Home Manager move is the durable fix.

#### B.1 Zen.app: policies via managed preferences, bundle untouched (2026-10-01)

**Current design (supersedes the bake + re-sign approach below).** Zen's DMG is
`undmg`-extracted into `$out/Applications/Zen.app` and that is *all* the darwin
overlay does — no `policies.json`, no icon baking, no `codesign`. Nothing is
written into the bundle, so **Mozilla's original Developer ID signature +
hardened runtime survive** (`Authority=Developer ID Application: Mauro Baladés
(9V5K9TP787)`, `flags=0x10000(runtime)`, `codesign --verify --deep --strict`
rc=0) and **no ad-hoc re-sign is needed**. The two features that used to force a
bundle rewrite are now delivered outside it:

- **Enterprise policies → macOS managed preferences.** Set via
  `targets.darwin.defaults."app.zen-browser.zen" = { EnterprisePoliciesEnabled =
  true; } // (import ./zen-policies.nix);` in `modules/home/macos-apps.nix` —
  **not** `programs.firefox`, whose profile management (`profiles.ini`,
  `user.js`, extension prefs) would risk taking over the owner's hand-built
  2.1 GB profile ("the profile trap" below). `modules/home/zen-policies.nix`
  stays the single policy source (the Linux `wrapFirefox` branch consumes it
  too).
  - **`defaults write` is required, not a raw `.plist` write.** macOS caches
    preferences; dropping a plist file into `~/Library/Preferences` does **not**
    invalidate the cache, so Zen never sees it. Zen issue
    [zen-browser/desktop#12363](https://github.com/zen-browser/desktop/issues/12363)
    (closed "not a bug") confirms `defaults write app.zen-browser.zen <Key>
    <value>` is the supported mechanism. home-manager's `targets.darwin.defaults`
    writer emits `run /usr/bin/defaults import app.zen-browser.zen
    <generated.plist>` (verified in the generated `activate` and its
    `app.zen-browser.zen.plist`), which goes through the `defaults` CLI and
    flushes the cache — so the Nix→plist translation (nested `ExtensionSettings`,
    `Preferences` with `Status = "locked"`, bools→`true/false`, ints staying
    ints) is what Zen ends up reading. Confirmed surviving the conversion with
    `plutil -p`.

  **Verified empirically (headless, 2026-10-01).** Importing the module's exact
  generated plist via `defaults import` and launching the pristine built bundle
  headless, then reading `Services.policies` over Marionette
  (`-remote-allow-system-access` → chrome context), showed all policies active:
  `DisableTelemetry`, `DisableFirefoxStudies`, `DisableAppUpdate`,
  `ManualAppUpdateOnly`, `DisableFirefoxAccounts`, `DisableAccounts`,
  `DisableFirefoxScreenshots`, `OverrideFirstRunPage`, `OverridePostUpdatePage`,
  `DontCheckDefaultBrowser`, `DisplayBookmarksToolbar`, `EnableTrackingProtection`,
  `SearchEngines`, `Preferences` (all 19, `signon.rememberSignons` /
  `browser.contentblocking.category` reported locked) and `ExtensionSettings`
  (all 11 extensions). `DisablePocket` is set in `zen-policies.nix` but is
  **absent from `getActivePolicies()`** — Firefox removed the Pocket policy
  (Pocket was discontinued 2025); it is inert, not a misconfiguration. The same
  result was visible in a headless `about:policies` screenshot (policies listed
  under "Active"). **When re-verifying, prefer the Marionette read over an
  OCR'd screenshot** — the screenshot is legible but OCR mis-reads the long
  extension IDs.
- **Custom icon → `FinderInfo` xattr only.** `home.activation.zenIcon`
  (`NSWorkspace setIcon:forFile:options:2`) applies it to the Home Manager copy;
  since the bundle is no longer modified this is the *only* icon mechanism.

**Launch test (verified 2/2).** A temp copy of the built bundle `open`-ed twice
started the process both times (`pgrep` confirmed the
`/private/tmp/zenlaunch/.../zen` path), then the process was killed. Real prefs
were exported/restored around the test and the real `installs.ini` /
`profiles.ini` / `Profiles/` were confirmed byte-identical afterwards.

**What follows is the HISTORICAL approach — superseded, kept so the reasoning
isn't repeated blindly.** It shipped baking the icon and `policies.json` into a
`undmg`-extracted bundle with Mozilla's Developer ID signature intact → the
code-signature **seal broke** → macOS reported "Zen.app is damaged and can't be
opened" and refused to launch. The then-fix was an **ad-hoc re-sign** as the
last install step.

**The two false leads — do not repeat them.**

- *"The re-sign broke it."* Wrong — the re-sign is what **fixed** it. A single
  flaky `open` trial made the un-re-signed store bundle look like it worked. A
  repeated A/B matrix (2 rounds each) settled it: no-re-sign → FAILS 2/2,
  ad-hoc re-sign → LAUNCHES 2/2. **Always repeat launch tests; one `open` is not
  evidence.**
- *"The store bundle launches, so the deployed copy is the problem."* Same flaky
  trial, same error. The deployed copy was a **stale generation** built before
  the re-sign was added.

**The verified mechanism of that era.** A broken seal alone is **fatal**
(Gatekeeper kills the app). An ad-hoc signature is **not** fatal — it was the
cure, because `--sign -` drops the hardened-runtime flag. Re-signing ad-hoc
**with** `--options runtime` **fails** (the flag comes back). The better fix is
the one now in place: **write nothing into the bundle**, so there is no seal to
break and no re-sign to keep.

**`spctl` vs launch — not the same gate.** `spctl -a -vvv -t exec` *assesses*
against a notarized Developer ID trust anchor and will report an ad-hoc bundle
as "rejected" — yet the app still **launches** (verified). Do not treat an
`spctl` rejection as proof the app is broken; test an actual launch. Conversely,
a broken seal *does* block launch even when `codesign --verify` passes — so
check both, and trust the launch test.

**The icon display trap.** Baking the icon is necessary but **not sufficient**:
macOS may prefer the bundle's own `Assets.car` over any baked `.icns`. The
reliable override is the **FinderInfo xattr** written by the `home.activation`
step (§B). This is why the original design used it — and why removing it (in
favour of baking alone) made the custom icon disappear. With the bundle now
untouched the xattr is also the *only* mechanism.

**The profile trap — moving the app spawns a fresh profile.** Zen keys its
"install" identity by the **app's filesystem path** (a hash in
`~/Library/Application Support/zen/installs.ini`). Moving the app from
`/Applications/Nix Apps/Zen.app` to `$HOME/Applications/Home Manager Apps/Zen.app`
changes that hash, so Zen treats it as a **brand-new install** and creates an
empty profile — your real profile (bookmarks, logins, containers) is left
behind. Fix: remap the new install hash to the existing profile in
`installs.ini` (and `profiles.ini`), e.g.

```
[7CCE27C76CD2D5B5]              # hash of $HOME/Applications/Home Manager Apps/Zen.app
Default=Profiles/z8ofj1q4.Default (release)
Locked=1
```

Back up both `.ini` files first. Also: **test launches create junk profiles** —
a harness that launches Zen repeatedly litters `Profiles/` with empty
`Default (release)-N` dirs and repoints `installs.ini` at them. Clean those up
and restore the real profile afterwards.

**Stale Spotlight / LaunchServices entries.** Old
`/nix/store/.../Applications/Zen.app` bundles stay indexed by Spotlight and
registered with LaunchServices. `lsregister -u <path>` unregisters them but does
**not** purge the Spotlight index — those entries clear when the store paths are
GC'd. `open -a Zen` resolves the name across ALL registrations, so a stale one
can win and produce "damaged".


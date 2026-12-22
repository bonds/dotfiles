# Python CLI/TUI apps

- **Prefer the release WHEEL over the sdist** when the project ships prebuilt web-UI assets — sdists often omit them and the CLI errors at runtime ("No page is built").
- **`format = "wheel"` installs NOTHING if `src` is not named `*.whl`** (wheelUnpackPhase copies to `dist/<src.name>` and the installer only matches `dist/*.whl`). Name the fetch `<pkg>-<ver>-py3-none-any.whl`.
- **Detached child processes do NOT inherit the wrapper's in-process `sys.path`.** If a package re-spawns itself via `[sys.executable, "-m", "<pkg>"]`, export `PYTHONPATH` (the package's own site-packages + propagated deps) via `makeWrapperArgs`, or the child dies with `No module named <pkg>`.
- **Version-range mismatch with nixpkgs?** Override the single dep with `overridePythonAttrs` and set `dontCheckRuntimeDeps = true` rather than letting the mismatch fail the build.
- **CLI tools never appear in Spotlight** (no .app bundle) — expected, not a bug.

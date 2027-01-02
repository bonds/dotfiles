# icloudpd 1.37.1 — iCloud Photos downloader (iCloud.com web client emulation).
#
# Nixpkgs 26.11 ships 1.34.0, which predates the December 2026 sign-in fixes
# (1.36.2 adds the X-Apple-Frame-Id header Apple now requires; 1.37.1 fixes the
# repeated-failed-sign-in lockout). Track the release here until nixpkgs bumps.
# Upstream: https://github.com/icloud-photos-downloader/icloud_photos_downloader
{
  lib,
  python314Packages,
  fetchFromGitHub,
}:
python314Packages.buildPythonApplication (finalAttrs: {
  pname = "icloudpd";
  version = "1.37.1";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "icloud-photos-downloader";
    repo = "icloud_photos_downloader";
    tag = "v${finalAttrs.version}";
    hash = "sha256-gTmL/IDqrcdjbw2I0MgJD7rLKAAKb8tDohXKEUyqhnU=";
  };

  # Adds an opt-in `BurstFrames` album (ICLOUDPD_BURST_FRAMES=1) that lists
  # every frame of every burst stack through the CloudKit change feed.
  # iCloud's index-backed listing leaves out unpicked burst frames
  # (ZVISIBILITYSTATE=2), so the normal library/Hidden/Bursts passes miss them.
  patches = [./burst-frames.patch];

  pythonRelaxDeps = true;

  dependencies = with python314Packages; [
    certifi
    flask
    keyring
    keyrings-alt
    piexif
    pytz
    requests
    schema
    srp
    tqdm
    typing-extensions
    tzlocal
    urllib3
    waitress
    tzdata
    fido2
  ];

  build-system = with python314Packages; [setuptools];

  nativeCheckInputs = with python314Packages; [
    freezegun
    mock
    pytest-timeout
    pytestCheckHook
    vcrpy
  ];

  preBuild = ''
    substituteInPlace pyproject.toml \
      --replace-fail "setuptools==84.2.1" "setuptools" \
      --replace-fail "wheel==0.48.0" "wheel"

    substituteInPlace src/foundation/__init__.py \
      --replace-fail "0.0.1" "${finalAttrs.version}"
  '';

  meta = {
    homepage = "https://github.com/icloud-photos-downloader/icloud_photos_downloader";
    description = "iCloud Photos Downloader";
    license = lib.licenses.mit;
    mainProgram = "icloudpd";
    platforms = lib.platforms.linux;
  };
})

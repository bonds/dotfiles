# photo-export recorded truncated videos as backed up; PhotoKit hides the locked Hidden album

**Date:** 2027-01-01

## Symptom

Backup on sophrosyne was 245 GiB vs 795 GiB of local originals: videos were tiny (IMG_1483.mov 55 KB vs 3.5 GB) and the manifest said every asset was done. Fetching with includeHiddenAssets=true still returned 0 hidden assets and the Hidden smart album was empty.

## Cause

photo-export skipped any remote path where photo_sftp_stat(...) > 0 (existence, not size) and then appended the UUID to the manifest, so a video upload cut short stayed partial forever. Separately, macOS 27 keeps the Hidden album behind Touch ID/password by default, and PhotoKit returns nothing to third-party apps while that lock is on (includeHiddenAssets is ignored); syndication-scope assets (savedAssetType 12) are also never returned by PhotoKit.

## Fix

Verify remote size against PHAssetResource dataSize via a directory listing and never overwrite; upload to .part then rename; export every PHAssetResource (Live Photo paired video, edited renders, adjustments); turn off Photos > Settings > General 'Use Touch ID or Password' to include hidden assets; copy scoped/syndication originals from the library filesystem using the Photos DB.

## See also

- .config/nix/pkgs/photokit-export/photo-export.swift
- .config/nix/pkgs/photokit-export/photoexport_core.swift

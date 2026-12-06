# The minecraft server is a rootless podman user unit, and a stopped one stays stopped across an activation

**Date:** 2026-12-06

## Symptom

After `nr` on sophrosyne the minecraft (and dontstarve) container is not running, though the activation succeeded and the unit is `wantedBy = default.target`.

## Cause

The containers are rootless podman units in the *user* manager, and `wantedBy = default.target` only starts them when that manager starts. A service stopped with `systemctl --user stop` is not restarted by a rebuild — nothing in the activation starts it again.

## Fix

`systemctl --user start minecraft dontstarve` over ssh, then `podman ps` to confirm. Their data lives on the ZFS dataset `dragon/containers`, not the old docker directories, so a stopped service is the only symptom — nothing is lost.

## Evidence

- `session://opencode/ses_0d0d173b1ffe62q5Mv7L5sXUg2#turn-143`

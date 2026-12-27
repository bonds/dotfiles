# A Secretive push that hangs with no TouchID prompt means the agent is wedged

**Date:** 2026-12-27

## Symptom

git push hangs indefinitely with no output — e.g. `git push --no-verify origin main` sitting 17 minutes in `ssh git@github.com git-receive-pack` — and no TouchID prompt appears even though Scott is at the machine. `SSH_AUTH_SOCK=<Secretive socket> ssh-add -l` also hangs instead of returning. This differs from the unanswered-prompt failures (Permission denied, Connection closed, communication with agent failed) where the handshake dies: here it never finishes and never prompts.

## Cause

Secretive's SecretAgent process can wedge after an earlier unanswered or timed-out approval. The socket still exists and accepts connections, but the agent never surfaces a TouchID prompt and never answers the signing request, so ssh blocks forever.

## Fix

Do not wait or loop: check the process tree to see which ssh/git-receive-pack is hung, kill the stuck push-both/push, restart the agent with `launchctl kickstart -k gui/$(id -u)/com.maxgoedjen.Secretive.SecretAgent`, confirm the socket is recreated, then retry the push once — the TouchID prompt appears normally afterwards. Run push-both redirected to a log (`bin/push-both 2>&1 | tee /tmp/push-both.log`) so the stage is visible while it runs.

## See also

- docs/learnings/2026-10-19-secretive-touchid-closes-the-connection.md

# fish 4.9 waits for background compound commands, and `$$` is not its pid

**Date:** 2026-12-22

## Symptom

`bin/darwin/macos-defaults` failed to parse with `fish: $$ is not the pid. In fish, please use $fish_pid.` After replacing `$$` with `$fish_pid`, running the script still hung forever even though the background keepalive loop was supposed to exit when the script finished. A minimal `while true; sleep 0.2; end & echo after` in fish 4.9.3 also never reached `echo after`.

## Cause

Fish has no `$$`; the current shell pid is `$fish_pid`. Fish also treats backgrounded compound commands (`while`/`for`, `begin`, or a function call) differently from a simple external command: in fish 4.9.3 the shell waits for the compound job, so a background loop that checks the parent pid deadlocks. (`sleep 5 &` is asynchronous; `begin; sleep 5; end &` is not.)

## Fix

Use `$fish_pid` for the parent pid, and run a long-lived background loop as an external command, e.g. `sh -c 'while kill -0 "$1" 2>/dev/null; do ...; sleep 60; done' sh "$fish_pid" >/dev/null 2>&1 &`. Redirect the background job's stdout/stderr so it cannot hold a command substitution open. `bin/tests/macos-defaults-test.sh` runs the script with stub tools and would hang or fail if the loop regresses.

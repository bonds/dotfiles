# No flock holds a file across processes on macOS, and launchd's PATH hides what the shell found

**Date:** 2026-12-06

## Symptom

A launchd job's err log says `flock: command not found` while the same script locks correctly when run by hand, so two runs overlap and the job corrupts its own output.

## Cause

util-linux's flock is Linux-only; macOS ships no /usr/bin/flock. The environment is the second half of the trap: launchd hands the job a minimal PATH, so a tool that resolves in an interactive shell may not resolve under the agent.

## Fix

Lock with `mkdir`: atomic on every filesystem, needs no PATH, and writing the pid inside the lock dir makes a stale lock recoverable (bin/photos-backup:40). Verify through `launchctl kickstart`, never by hand — a hand run inherits the interactive PATH and cannot reproduce the bug.

## Evidence

- `session://opencode/ses_06e0f7ff2ffeOxe9VCDLWNeqY3#turn-14`

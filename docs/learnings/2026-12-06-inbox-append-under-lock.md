# The memory inbox is one file with several writers — append under a lock

**Date:** 2026-12-06

## Symptom

A hook that reads the inbox, adds its line and writes the file back duplicates every line already there, or drops the line another harness wrote in between.

## Cause

pi, omp, opencode, hermes and osaurus all append to one inbox. `learnings-capture.ts` rewrote the whole file on every append and duplicated the entire inbox (pi/01a15056). Two writers and one file make a read-modify-write a lost update, not an append.

## Fix

Append through `mem inbox add`, which holds an exclusive `flock` around the write, and never rewrite the file from a hook. Append-only keeps a duplicate visible as a bug instead of silent corruption.

## Evidence

- `session://pi/01a15056-4f3b-772d-9154-46ca65e09141`

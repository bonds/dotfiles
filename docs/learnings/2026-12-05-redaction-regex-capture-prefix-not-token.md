# A redaction regex must capture the prefix, not the token — otherwise it logs the secret and labels it redacted

**Date:** 2026-12-05

## Symptom

A secret scrubber appeared to work — its output read `Bearer «redacted»` — while the log line actually contained the full token: `Bearer sk-abcdefghijklmnopqrstuvwx«redacted»`. Nothing failed, nothing warned; the only symptom is a leaked key in a file that looks redacted.

## Cause

The pattern was `re.compile(r"\b(sk-[A-Za-z0-9_\-]{16,})")` — the capture group wrapped the whole token — and the replacement was `m.group(1) + "«redacted»"`. So the match was re-emitted verbatim and then labelled redacted, in a file whose whole job is to keep secrets out of a log that lands in a public repo. The same shape was in all five patterns. It only surfaced because a probe printed the scrubber's output instead of asserting a property of it.

## Fix / takeaway

Capture the PREFIX, leave the secret outside the group: `re.compile(r"\b(sk-)[A-Za-z0-9_\-]{16,}")` with `m.group(1) + "«redacted»"`, and assert the property — feed a known token, check the token is absent from the output — not just that the output looks redacted. Six cases verified (`sk-`, `ghp_`, `github_pat_`, `api_key:`, `{"apiKey":`, and a clean string). The fixed scrubber is `.config/nix/pkgs/agent-proxy/mitm-tee.py`.

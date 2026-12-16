# macOS curl fails with 'cert already in hash table' against some TLS hosts

**Date:** 2026-12-15

## Symptom

curl https://api.deepinfra.com/models/list exits 35 with 'TLS connect error: error:0BFFF065:x509 certificate routines:CRYPTO_internal:cert already in hash table'.

## Cause

The curl build on this machine rejects /etc/ssl/certs/ca-certificates.crt when the same CA is present more than once; python3's urllib (Security framework) is unaffected.

## Fix

Use python for the fetch: python3 -c 'import json,urllib.request; print(json.load(urllib.request.urlopen("https://api.deepinfra.com/models/list"))[0])'

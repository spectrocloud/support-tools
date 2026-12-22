# PS-4027 — Redact Palette edge tokens and encoded Helm release secrets

## Intent and why

Support bundles can currently carry two credential classes past `redact-registry-credentials()`:

1. Palette edge tokens (`edgeHostToken`, pairing/JWT/API token fields) in `/oem`, CRs, logs and cluster dumps.
2. Helm 3 release payloads in `k8s/cluster-resources/secrets/*.yaml`: `data.release` is
   base64(base64(gzip(JSON))) and the JSON contains release `config` values and the rendered
   `manifest`, so regex redaction never sees the secrets inside.

Bundles are uploaded to Spectro support and stored on edge hosts; these are recoverable tenant /
cluster credentials (High, BBP-482 and 11 duplicate reports).

## Goals

- No `edgeHostToken` or token/JWT/API-key credential values survive in collected text files.
- Helm release secret payloads are decoded, credential values redacted, and re-encoded in place,
  preserving release structure (name, namespace, version, status, chart, manifest shape) for
  troubleshooting.
- Behaviour documented in both READMEs; regression test with synthetic secrets.

## Non-goals

- Broad `PS-4050` redaction (kubernetes `env:` pairs, macOS paths, journal logs, all token-shaped
  keys). This change adds the Palette/token key names named in PS-4027.
- Redacting arbitrary base64 `Secret` manifests inside Helm payloads where the key name is not
  credential-like. (Revisit with PS-4050 if needed.)
- Shared library extraction: both scripts remain standalone single-file downloads, so the helper
  stays mirrored in both.

## Constraints

- POSIX-ish bash with `grep`/`sed`/`awk`/`base64`/`gzip` only — no python/jq dependency.
- Must work with GNU sed (Linux edge hosts) and BSD sed (macOS infrastructure runs); base64
  decode/encode flags differ between GNU/BSD, so detect once.
- `console.log` remains skipped (tee is still writing it).
- Fail closed: if a Helm `release:` value cannot be decoded as expected, replace the value with a
  redaction marker rather than leaving the original.

## Approaches considered

1. **Decode-and-redact in place (chosen).** Extend key rules and add a Helm payload pass that
   decodes `release` base64/gzip layers, applies credential-key rules to JSON and escaped manifest
   YAML, re-encodes with the same layers and writes back.
2. **Sanitized metadata only** — replace `data.release` with a marker/summary. Simpler and stronger
   guarantee, but loses values/manifest details support uses.
3. **Drop Helm secret collection** — simplest, loses Helm release visibility.

## Design

- Rename `redact-registry-credentials()` to `redact-credentials()` in both scripts (call site in
  `archive()`); extend key keywords to include `token`, `jwt`, `apikey`/`api_key`, `clientsecret`/
  `client_secret`, `privatekey`/`private_key`, `tls.key`, keeping existing registry rules.
- Add escaped-YAML key rule (`\n  key: value`) so keys inside Helm `manifest` strings are masked
  after JSON escaping. Existing quoted JSON rule already handles `"key":"value"` and escaped
  `\"key\":\"value\"`.
- Add `redact-helm-release-secrets()` called from `archive()` after `redact-credentials()`:
  - For each `k8s/cluster-resources/secrets/*.yaml`, for each `release: <base64>` line, decode the
    outer k8s base64, optional inner base64, optional gzip, verify JSON, redact with the shared
    rules, re-gzip/re-base64 preserving the original layer shape, replace the line value.
  - On any decode failure, substitute a literal `REDACTED` for the value.
- Helpers: portable base64 encode/decode detection (`base64 -w0`/`base64 -d` vs macOS
  `base64 -D`/no-wrap, with `openssl base64 -A/-d -A` fallback); GNU/BSD `sed -i` detection reused
  from infra script (edge script gets the same check).
- Tests: `support-bundle/tests/test-redaction.sh` extracts the redaction functions from both
  scripts, builds synthetic files (edgeHostToken, JWT/API token, Helm secret with gzipped and
  ungzipped JSON payload containing `password`+`edgeHostToken`), runs redaction, and asserts the
  secret values are gone while keys/structure remain. Run on macOS and Linux.
- Docs: update the sanitization paragraph in `README-infra.md` and `README-edge.md` and the
  "Secrets are not collected" note in `README-edge.md`.

## Decisions left open / calls made

- Key list intentionally stops short of generic `secret` keys to avoid redacting `secretName`/
  `secretRef` pointers; PS-4050 widens coverage later.
- Keep function scope limited to collected text files; binary files stay skipped by `grep -I`.

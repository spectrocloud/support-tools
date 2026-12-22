#!/usr/bin/env bash
# Regression tests for support bundle credential redaction.
# Extracts the redaction functions from each standalone script so the test
# does not require running a full bundle collection.

set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SUPPORT_BUNDLE_DIR=$(cd "$SCRIPT_DIR/.." && pwd)

test_b64decode() {
  if printf 'QQ==' | base64 --decode >/dev/null 2>&1; then
    base64 --decode
  else
    base64 -D
  fi
}

test_b64encode() {
  base64 | tr -d '\n'
}

test_decode_release() {
  local value="$1" gzfile jsonfile d1 out_prefix="$2"
  d1="${out_prefix}.d1"
  gzfile="${out_prefix}.gz"
  jsonfile="${out_prefix}.json"
  printf '%s' "$value" | test_b64decode > "$d1" 2>/dev/null || true
  if gzip -t "$d1" 2>/dev/null || grep -q '^[[:space:]]*{' "$d1" 2>/dev/null; then
    cp "$d1" "$gzfile"
  else
    test_b64decode < "$d1" > "$gzfile" 2>/dev/null || true
  fi
  if gzip -t "$gzfile" 2>/dev/null; then
    gzip -dc "$gzfile" > "$jsonfile" 2>/dev/null || true
  else
    cp "$gzfile" "$jsonfile"
  fi
}

extract_function() {
  local script="$1" name="$2"
  awk -v decl="function ${name}() {" '
    $0 == decl { printing = 1 }
    printing { print }
    printing && $0 == "}" { exit }
  ' "$script"
}

make_functions_file() {
  local script="$1" out="$2"
  shift 2
  : > "$out"
  local fn
  for fn in "$@"; do
    extract_function "$script" "$fn" >> "$out"
    printf '\n' >> "$out"
  done
}

run_suite() {
  local script="$1"
  local suite_name
  suite_name=$(basename "$script")
  local failures=0
  local workdir
  workdir=$(mktemp -d)

  local funcfile="$workdir/functions.sh"
  make_functions_file "$script" "$funcfile" \
    redaction-rules redact-credentials \
    b64-decode b64-encode redact-helm-release-value redact-helm-release-secrets

  local required_fn missing=0
  for required_fn in redaction-rules redact-credentials \
                     b64-decode b64-encode \
                     redact-helm-release-value redact-helm-release-secrets; do
    if ! grep -q "function ${required_fn}()" "$funcfile"; then
      echo "FAIL [$suite_name]: function ${required_fn} not found"
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    rm -rf "$workdir"
    return 1
  fi

  local root="$workdir/root"
  mkdir -p "$root"
  cat > "$root/edge.txt" <<'EOF'
edgeHostToken: YAML_EDGE_TOKEN
apiKey: "API_KEY_VALUE"
jwt: JWT_VALUE
{"edgeHostToken":"JSON_EDGE_TOKEN","api_token":"API_TOKEN_VALUE","jwt":"JWT_JSON"}
password: REG_PASSWORD_VALUE
secretName: keep-secret-ref
EOF

  local helm_root="$workdir/helmroot"
  local secrets_dir="$helm_root/k8s/cluster-resources/secrets"
  mkdir -p "$secrets_dir"
  local release_json='{"name":"myrelease","info":{"status":"deployed"},"config":{"password":"CONFIG_PW_SECRET","edgeHostToken":"CONFIG_EDGE_SECRET"},"manifest":"---\napiVersion: v1\nkind: Secret\ndata:\n  password: MANIFEST_PW_SECRET\n  edgeHostToken: MANIFEST_EDGE_SECRET\n  other: keepme\n","version":1}'
  local case_a case_b case_c case_d
  case_a=$(printf '%s' "$release_json" | gzip -c | test_b64encode | test_b64encode)
  case_b=$(printf '%s' "$release_json" | gzip -c | test_b64encode)
  case_c=$(printf '%s' "$release_json" | test_b64encode | test_b64encode)
  case_d=$(printf 'not-json' | test_b64encode)

  cat > "$secrets_dir/ns.yaml" <<EOF
apiVersion: v1
items:
- apiVersion: v1
  data:
    release: ${case_a}
  kind: Secret
  metadata:
    name: rel-a
    secretName: keep-secret-ref
  type: helm.sh/release.v1
- apiVersion: v1
  data:
    release: ${case_b}
  kind: Secret
  metadata:
    name: rel-b
  type: helm.sh/release.v1
kind: List
EOF

  cat > "$secrets_dir/plain.yaml" <<EOF
apiVersion: v1
data:
  release: ${case_c}
kind: Secret
metadata:
  name: rel-plain
type: helm.sh/release.v1
EOF

  cat > "$secrets_dir/bad.yaml" <<EOF
apiVersion: v1
data:
  release: ${case_d}
kind: Secret
metadata:
  name: rel-bad
type: helm.sh/release.v1
EOF

  (
    techo() { :; }
    TMPDIR="$workdir"
    # shellcheck disable=SC1090
    source "$funcfile"
    redact-credentials "$root" >/dev/null 2>&1
    redact-helm-release-secrets "$helm_root" >/dev/null 2>&1
  )

  local file="$root/edge.txt"
  local secret
  for secret in YAML_EDGE_TOKEN API_KEY_VALUE JWT_VALUE JSON_EDGE_TOKEN \
                API_TOKEN_VALUE JWT_JSON REG_PASSWORD_VALUE; do
    if grep -Fq -- "$secret" "$file"; then
      echo "FAIL [$suite_name]: secret '$secret' still present"
      failures=$((failures + 1))
    fi
  done

  for expected in 'edgeHostToken:' 'secretName: keep-secret-ref' 'REDACTED'; do
    if ! grep -Fq -- "$expected" "$file"; then
      echo "FAIL [$suite_name]: expected '$expected' missing"
      failures=$((failures + 1))
    fi
  done

  # Helm cases: no fixture secret may remain anywhere in the secret YAML files.
  local helm_file
  for helm_file in "$secrets_dir"/*.yaml; do
    for secret in CONFIG_PW_SECRET CONFIG_EDGE_SECRET MANIFEST_PW_SECRET MANIFEST_EDGE_SECRET; do
      if grep -Fq -- "$secret" "$helm_file"; then
        echo "FAIL [$suite_name]: Helm secret '$secret' still present in $(basename "$helm_file")"
        failures=$((failures + 1))
      fi
    done
  done

  # Decode each redacted release payload and verify structure is kept.
  local json_count=0 val tmp_base decoded
  while IFS= read -r val; do
    tmp_base="$workdir/decoded-${json_count}"
    test_decode_release "$val" "$tmp_base"
    decoded="${tmp_base}.json"
    json_count=$((json_count + 1))
    if ! grep -Fq -- 'myrelease' "$decoded"; then
      echo "FAIL [$suite_name]: decoded release #$json_count lost name 'myrelease'"
      failures=$((failures + 1))
    fi
    if ! grep -Fq -- 'keepme' "$decoded"; then
      echo "FAIL [$suite_name]: decoded release #$json_count lost non-secret manifest content"
      failures=$((failures + 1))
    fi
    if ! grep -Fq -- '"password":"REDACTED"' "$decoded"; then
      echo "FAIL [$suite_name]: decoded release #$json_count did not redact config password"
      failures=$((failures + 1))
    fi
    if ! grep -Fq -- '"edgeHostToken":"REDACTED"' "$decoded"; then
      echo "FAIL [$suite_name]: decoded release #$json_count did not redact config edgeHostToken"
      failures=$((failures + 1))
    fi
    for secret in CONFIG_PW_SECRET CONFIG_EDGE_SECRET MANIFEST_PW_SECRET MANIFEST_EDGE_SECRET; do
      if grep -Fq -- "$secret" "$decoded"; then
        echo "FAIL [$suite_name]: decoded release #$json_count still contains '$secret'"
        failures=$((failures + 1))
      fi
    done
  done < <(awk '$1 == "release:" {print $2}' "$secrets_dir/ns.yaml" "$secrets_dir/plain.yaml")

  if [ "$json_count" -ne 3 ]; then
    echo "FAIL [$suite_name]: expected 3 decoded release payloads, got $json_count"
    failures=$((failures + 1))
  fi

  if ! grep -Fq -- 'release: REDACTED' "$secrets_dir/bad.yaml"; then
    echo "FAIL [$suite_name]: malformed Helm release was not replaced with REDACTED"
    failures=$((failures + 1))
  fi
  if grep -Fq -- "$case_d" "$secrets_dir/bad.yaml"; then
    echo "FAIL [$suite_name]: malformed Helm release payload still present"
    failures=$((failures + 1))
  fi

  local helm_meta
  for helm_meta in 'kind: Secret' 'type: helm.sh/release.v1' 'secretName: keep-secret-ref'; do
    if ! grep -Fq -- "$helm_meta" "$secrets_dir/ns.yaml"; then
      echo "FAIL [$suite_name]: Helm metadata '$helm_meta' missing"
      failures=$((failures + 1))
    fi
  done

  rm -rf "$workdir"
  if [ "$failures" -eq 0 ]; then
    echo "PASS [$suite_name]"
    return 0
  fi
  echo "FAIL [$suite_name]: $failures assertion(s) failed"
  return 1
}

overall=0
for script in "$SUPPORT_BUNDLE_DIR/support-bundle-infra.sh" \
              "$SUPPORT_BUNDLE_DIR/support-bundle-edge.sh"; do
  if ! run_suite "$script"; then
    overall=1
  fi
done
exit "$overall"

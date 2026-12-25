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
    redact-block-scalars redact-escaped-block-scalars \
    is-gzip-file json-structure-valid \
    b64-decode b64-encode redact-helm-release-value redact-helm-release-secrets

  local required_fn missing=0
  for required_fn in redaction-rules redact-credentials \
                     redact-block-scalars redact-escaped-block-scalars \
                     is-gzip-file json-structure-valid \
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
edgeHostToken: "YAML_ESC_QUOTE_SECRET\"YAML_ESC_SUFFIX"
password: "PW_ESC_PREFIX\"PW_ESC_SUFFIX"
edgeHostToken: |
  YAML_BLOCK_SECRET
EOF
  cat > "$root/hyphen.txt" <<'EOF'
api-key: API_KEY_HYPHEN_SECRET
client-secret: CLIENT_SECRET_HYPHEN_SECRET
private-key: PRIVATE_KEY_HYPHEN_SECRET
tls-key: TLS_KEY_HYPHEN_SECRET
api-key: |
  HYPHEN_BLOCK_SECRET
EOF
  cat > "$root/docker.txt" <<'EOF'
.dockerconfigjson: DOCKER_YAML_SECRET
.dockerconfigjson="DOCKER_RULE3_SECRET"
data .dockerconfigjson=DOCKER_RULE4_SECRET
.dockerconfigjson: |
  DOCKER_BLOCK_SECRET
EOF

  local helm_root="$workdir/helmroot"
  local secrets_dir="$helm_root/k8s/cluster-resources/secrets"
  mkdir -p "$secrets_dir"
  local release_json='{"name":"myrelease","info":{"status":"deployed"},"config":{"password":"CONFIG_PW\"LEAK_CFG_SUFFIX","edgeHostToken":"CONFIG_EDGE_SECRET","api_key":"API_CONFIG_SECRET"},"manifest":"---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: s\ndata:\n  other: keepme\n  password: |\n    MANIFEST_BLOCK_SECRET\n  other2: keepme2\n  PASSWORD=\"MANIFEST_KV_SECRET\"\n  DB_TOKEN=MANIFEST_TOKEN_SECRET\n  password: \"MANIFEST_ESC_QUOTED\\\"LEAK_MANIFEST_WM_SUFFIX\"\n  edgeHostToken: \"TOK_ESC\\\"LEAK_TOK_SUFFIX\"\n  private-key: MANIFEST_HYPHEN_SECRET\n  .dockerconfigjson: MANIFEST_DOCKER_SECRET\n","version":1}'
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

  cat > "$secrets_dir/quoted.yaml" <<EOF
apiVersion: v1
data:
  release: "${case_a}"
kind: Secret
metadata:
  name: rel-quoted
type: helm.sh/release.v1
EOF

  cat > "$secrets_dir/meta.yaml" <<EOF
apiVersion: v1
data:
  release: ${case_b}
kind: Secret
metadata:
  labels:
    release: myapp
  name: rel-meta
type: helm.sh/release.v1
EOF

  cat > "$secrets_dir/comment.yaml" <<EOF
apiVersion: v1
data:
  release: ${case_b} # trailing comment
kind: Secret
metadata:
  name: rel-comment
type: helm.sh/release.v1
EOF

  cat > "$secrets_dir/block.yaml" <<EOF
apiVersion: v1
data:
  release: |
    ${case_a}
kind: Secret
metadata:
  name: rel-block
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

  cat > "$secrets_dir/truncated.yaml" <<EOF
apiVersion: v1
data:
  release: ${case_a:0:40}
kind: Secret
metadata:
  name: rel-truncated
type: helm.sh/release.v1
EOF

  cat > "$secrets_dir/illegal.yaml" <<EOF
apiVersion: v1
data:
  release: not_valid_base64_*_MANIFEST_BLOCK_SECRET
kind: Secret
metadata:
  name: rel-illegal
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
  local plain_secrets="YAML_EDGE_TOKEN API_KEY_VALUE JWT_VALUE JSON_EDGE_TOKEN API_TOKEN_VALUE JWT_JSON REG_PASSWORD_VALUE YAML_ESC_QUOTE_SECRET YAML_ESC_SUFFIX PW_ESC_PREFIX PW_ESC_SUFFIX YAML_BLOCK_SECRET"
  for secret in $plain_secrets; do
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

  local hyphen_file="$root/hyphen.txt"
  local hyphen_secrets="API_KEY_HYPHEN_SECRET CLIENT_SECRET_HYPHEN_SECRET PRIVATE_KEY_HYPHEN_SECRET TLS_KEY_HYPHEN_SECRET HYPHEN_BLOCK_SECRET"
  for secret in $hyphen_secrets; do
    if grep -Fq -- "$secret" "$hyphen_file"; then
      echo "FAIL [$suite_name]: hyphenated-key secret '$secret' still present"
      failures=$((failures + 1))
    fi
  done
  local docker_file="$root/docker.txt"
  local docker_secrets="DOCKER_YAML_SECRET DOCKER_RULE3_SECRET DOCKER_RULE4_SECRET DOCKER_BLOCK_SECRET"
  for secret in $docker_secrets; do
    if grep -Fq -- "$secret" "$docker_file"; then
      echo "FAIL [$suite_name]: dockerconfig secret '$secret' still present"
      failures=$((failures + 1))
    fi
  done

  local helm_secrets="CONFIG_PW CONFIG_EDGE_SECRET API_CONFIG_SECRET MANIFEST_BLOCK_SECRET MANIFEST_KV_SECRET MANIFEST_TOKEN_SECRET MANIFEST_ESC_QUOTED TOK_ESC LEAK_CFG_SUFFIX LEAK_MANIFEST_WM_SUFFIX LEAK_TOK_SUFFIX MANIFEST_HYPHEN_SECRET MANIFEST_DOCKER_SECRET"
  local helm_file
  for helm_file in "$secrets_dir"/*.yaml; do
    for secret in $helm_secrets; do
      if grep -Fq -- "$secret" "$helm_file"; then
        echo "FAIL [$suite_name]: Helm secret '$secret' still present in $(basename "$helm_file")"
        failures=$((failures + 1))
      fi
    done
  done

  # Decode each redacted release payload and verify structure + JSON validity.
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
    if ! grep -Fq -- 'other: keepme' "$decoded" || ! grep -Fq -- 'other2: keepme2' "$decoded"; then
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
    if command -v python3 >/dev/null 2>&1; then
      if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$decoded" 2>/dev/null; then
        echo "FAIL [$suite_name]: decoded release #$json_count is not valid JSON"
        failures=$((failures + 1))
      fi
    fi
    for secret in $helm_secrets; do
      if grep -Fq -- "$secret" "$decoded"; then
        echo "FAIL [$suite_name]: decoded release #$json_count still contains '$secret'"
        failures=$((failures + 1))
      fi
    done
  done < <(awk '$1 == "release:" && $2 != "myapp" {print $2}' \
             "$secrets_dir/ns.yaml" "$secrets_dir/plain.yaml" \
             "$secrets_dir/quoted.yaml" "$secrets_dir/meta.yaml")

  if [ "$json_count" -ne 5 ]; then
    echo "FAIL [$suite_name]: expected 5 decoded release payloads, got $json_count"
    failures=$((failures + 1))
  fi

  # Layer preservation: ns.yaml case A stays double-base64+gzip, case B single+gzip.
  local ns_vals=() v
  while IFS= read -r v; do
    ns_vals+=("$v")
  done < <(awk '$1 == "release:" {print $2}' "$secrets_dir/ns.yaml")
  if [ "${#ns_vals[@]}" -ne 2 ]; then
    echo "FAIL [$suite_name]: expected 2 release values in ns.yaml, got ${#ns_vals[@]}"
    failures=$((failures + 1))
  else
    printf '%s' "${ns_vals[0]}" | test_b64decode > "$workdir/a1" 2>/dev/null || true
    if gzip -t "$workdir/a1" 2>/dev/null || ! grep -q '^H4sI' "$workdir/a1"; then
      echo "FAIL [$suite_name]: double-base64+gzip layer shape not preserved"
      failures=$((failures + 1))
    fi
    test_b64decode < "$workdir/a1" > "$workdir/a2" 2>/dev/null || true
    if ! gzip -t "$workdir/a2" 2>/dev/null; then
      echo "FAIL [$suite_name]: re-encoded payload is not gzip at inner layer"
      failures=$((failures + 1))
    fi
    printf '%s' "${ns_vals[1]}" | test_b64decode > "$workdir/b1" 2>/dev/null || true
    if ! gzip -t "$workdir/b1" 2>/dev/null; then
      echo "FAIL [$suite_name]: single-base64+gzip layer shape not preserved"
      failures=$((failures + 1))
    fi
  fi

  local plain_val
  plain_val=$(awk '$1 == "release:" {print $2; exit}' "$secrets_dir/plain.yaml")
  printf '%s' "$plain_val" | test_b64decode > "$workdir/c1" 2>/dev/null || true
  if gzip -t "$workdir/c1" 2>/dev/null || grep -q '^[[:space:]]*{' "$workdir/c1" 2>/dev/null; then
    echo "FAIL [$suite_name]: double-base64+plain layer shape not preserved"
    failures=$((failures + 1))
  fi
  test_b64decode < "$workdir/c1" > "$workdir/c2" 2>/dev/null || true
  if ! grep -q '^[[:space:]]*{' "$workdir/c2" 2>/dev/null; then
    echo "FAIL [$suite_name]: inner plain payload is not JSON"
    failures=$((failures + 1))
  fi

  if ! (
    techo() { :; }
    # shellcheck disable=SC1090
    source "$funcfile"
    printf '{"a":"REDACTED"LEAK}' > "$workdir/broken.json"
    if json-structure-valid "$workdir/broken.json"; then exit 1; fi
    printf '{"a":"REDACTED"}' > "$workdir/valid.json"
    json-structure-valid "$workdir/valid.json"
  ); then
    echo "FAIL [$suite_name]: json-structure-valid check failed"
    failures=$((failures + 1))
  fi

  local redacted_file
  for redacted_file in bad.yaml comment.yaml block.yaml truncated.yaml illegal.yaml; do
    if ! grep -Fq -- 'release: REDACTED' "$secrets_dir/$redacted_file"; then
      echo "FAIL [$suite_name]: $redacted_file was not replaced with REDACTED"
      failures=$((failures + 1))
    fi
    if grep -Fq -- "$case_a" "$secrets_dir/$redacted_file" || \
       grep -Fq -- "$case_b" "$secrets_dir/$redacted_file" || \
       grep -Fq -- "$case_d" "$secrets_dir/$redacted_file"; then
      echo "FAIL [$suite_name]: original payload still present in $redacted_file"
      failures=$((failures + 1))
    fi
  done

  if ! grep -Fq -- 'release: myapp' "$secrets_dir/meta.yaml"; then
    echo "FAIL [$suite_name]: metadata label 'release: myapp' was over-redacted"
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

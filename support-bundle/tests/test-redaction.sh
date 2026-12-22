#!/usr/bin/env bash
# Regression tests for support bundle credential redaction.
# Extracts the redaction functions from each standalone script so the test
# does not require running a full bundle collection.

set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SUPPORT_BUNDLE_DIR=$(cd "$SCRIPT_DIR/.." && pwd)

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
  make_functions_file "$script" "$funcfile" redaction-rules redact-credentials

  if ! grep -q 'function redaction-rules()' "$funcfile" || \
     ! grep -q 'function redact-credentials()' "$funcfile"; then
    echo "FAIL [$suite_name]: redaction-rules or redact-credentials not found"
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

  (
    techo() { :; }
    TMPDIR="$workdir"
    # shellcheck disable=SC1090
    source "$funcfile"
    redact-credentials "$root" >/dev/null 2>&1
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

#!/usr/bin/env bash
# Regression tests for MongoDB support-bundle collection.
# Extracts mongo-eval()/mongo-status() from each standalone script and runs
# them against a fake kubectl + fake mongosh to verify credentials never
# appear in kubectl argv or get shell-interpreted.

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

create_fake_bin() {
  local bindir="$1"
  mkdir -p "$bindir"

  cat > "$bindir/fake-mongosh" <<'SH'
#!/usr/bin/env bash
{
  printf 'CALL\n'
  for a in "$@"; do printf 'ARG:%s\n' "$a"; done
} >> "$MONGO_ARGS_LOG"
js=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--eval" ]; then js="$a"; fi
  prev="$a"
done
if [ "${FAKE_FAIL_FIRST_RS:-0}" = "1" ] && [ "$js" = "rs.status()" ] && [ ! -f "$MONGO_FAIL_MARKER" ]; then
  : > "$MONGO_FAIL_MARKER"
  echo "not a replica set member" >&2
  exit 1
fi
case "$js" in
  "rs.status()") echo "ok" ;;
  *"JSON.stringify(rs.status()"*) echo '{"ok":1}' ;;
  *"JSON.stringify(rs.conf()"*) echo '{"conf":1}' ;;
  *printReplicationInfo*) echo "replication info" ;;
  *listDatabases*) echo "DB admin storageSize(MB)=1" ;;
  *) echo "ok" ;;
esac
exit 0
SH
  chmod 700 "$bindir/fake-mongosh"

  cat > "$bindir/kubectl" <<'SH'
#!/usr/bin/env bash
{
  printf 'CALL\n'
  for a in "$@"; do printf 'ARG:%s\n' "$a"; done
} >> "$KUBECTL_ARGS_LOG"

if [ "${1:-}" = "get" ]; then
  case "$*" in
    *"get pods"*)
      printf 'mongo-0\nmongo-1\n'
      exit 0
      ;;
    *spectromongosecret*)
      printf 'SECRET_CALL\n' >> "$SECRET_CALLS_LOG"
      printf '%s' "${FAKE_DB_PASSWORD:-}" | base64 | tr -d '\n'
      exit 0
      ;;
  esac
fi

args=("$@")
dash=-1
for ((i = 0; i < ${#args[@]}; i++)); do
  if [ "${args[$i]}" = "--" ]; then dash=$i; break; fi
done

if [ "${1:-}" = "exec" ] && [ "$dash" -ge 0 ]; then
  post=("${args[@]:dash+1}")
  if [ "${post[0]:-}" = "which" ]; then
    if [ "${post[1]:-}" = "mongosh" ]; then
      printf '%s\n' "${FAKE_MONGO_CMD:-fake-mongosh}"
      exit 0
    fi
    exit 1
  fi
  if [ "${post[0]:-}" = "test" ] && [ "${post[1]:-}" = "-f" ] && [ "${post[2]:-}" = "/var/mongodb/tls/ca.crt" ]; then
    if [ "${FAKE_TLS:-0}" = "1" ]; then exit 0; else exit 1; fi
  fi
  if [ "${post[0]:-}" = "df" ]; then
    printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n'
    printf '/dev/fake 1000 100 900 10%% /var/lib/mongodb\n'
    exit 0
  fi
  has_i=0
  for ((i = 0; i < dash; i++)); do
    if [ "${args[$i]}" = "-i" ]; then has_i=1; break; fi
  done
  if [ "$has_i" -eq 1 ]; then
    cat > "$KUBECTL_STDIN_LOG"
    "${post[@]}" < "$KUBECTL_STDIN_LOG"
    exit $?
  fi
  "${post[@]}"
  exit $?
fi

exit 0
SH
  chmod 700 "$bindir/kubectl"
}

fail() {
  echo "FAIL: $*"
  exit 1
}

assert_file_exists() {
  [ -f "$1" ] || fail "expected file missing: $1"
}

assert_file_absent() {
  [ ! -e "$1" ] || fail "unexpected file exists: $1"
}

assert_grep() {
  grep -Fq -- "$2" "$1" || fail "expected '$2' in $(basename "$1")"
}

assert_grep_exact() {
  grep -Fxq -- "$2" "$1" || fail "expected exact line '$2' in $(basename "$1")"
}

assert_not_grep() {
  if grep -Fq -- "$2" "$1"; then
    fail "unexpected '$2' in $(basename "$1")"
  fi
}

run_case() {
  local script="$1" name="$2" tls="$3" password="$4" fail_first="$5"
  local mongo_cmd="${6:-}"
  local unset_tls_password="${7:-0}"
  local work
  work=$(mktemp -d)
  trap 'rm -rf "$work"' RETURN
  password="${password//PLACEHOLDER/$work}"
  mongo_cmd="${mongo_cmd//PLACEHOLDER/$work}"
  create_fake_bin "$work/bin"
  make_functions_file "$script" "$work/funcs.sh" mongo-eval mongo-status

  if ! grep -q 'function mongo-eval()' "$work/funcs.sh" || \
     ! grep -q 'function mongo-status()' "$work/funcs.sh"; then
    echo "FAIL [$name]: mongo-eval or mongo-status not found"
    rm -rf "$work"
    return 1
  fi

  (
    export PATH="$work/bin:$PATH"
    export FAKE_TLS="$tls"
    export FAKE_DB_PASSWORD="$password"
    export FAKE_FAIL_FIRST_RS="$fail_first"
    export MONGO_ARGS_LOG="$work/mongo-args.log"
    export KUBECTL_ARGS_LOG="$work/kubectl-args.log"
    export KUBECTL_STDIN_LOG="$work/kubectl-stdin.log"
    export SECRET_CALLS_LOG="$work/secret-calls.log"
    export MONGO_FAIL_MARKER="$work/fail-marker"
    export TMPDIR="$work/tmp"
    export IS_ENTERPRISE_CLUSTER=true
    if [ -n "$mongo_cmd" ]; then
      export FAKE_MONGO_CMD="$mongo_cmd"
    else
      export FAKE_MONGO_CMD="$work/bin/fake-mongosh"
    fi
    if [ "$tls" = "1" ]; then
      export MONGODB_INITDB_ROOT_USERNAME="tlsuser"
      if [ "$unset_tls_password" = "1" ]; then
        unset MONGODB_INITDB_ROOT_PASSWORD
      else
        export MONGODB_INITDB_ROOT_PASSWORD="$password"
      fi
    else
      unset MONGODB_INITDB_ROOT_USERNAME MONGODB_INITDB_ROOT_PASSWORD
    fi
    techo() { :; }
    # shellcheck disable=SC1090
    source "$work/funcs.sh"
    mongo-status >"$work/run.out" 2>&1
    echo "$?" > "$work/run.rc"
  )

  local rc
  rc=$(cat "$work/run.rc" 2>/dev/null || echo 99)
  local injected="$work/injected"
  local injected_bt="$work/injected_bt"
  local tls_injected="$work/tls_injected"
  local cmd_injected="$work/cmd_injected"

  if [ "$tls" = "1" ] && [ "$unset_tls_password" = "1" ]; then
    [ ! -e "$injected" ] || fail "standard injection file created"
    [ ! -e "$tls_injected" ] || fail "TLS injection file created"
    [ ! -e "$cmd_injected" ] || fail "command injection file created"
    assert_file_exists "$work/tmp/mongo/status.txt"
    assert_not_grep "$work/kubectl-args.log" "$password"
    rm -rf "$work"
    return 0
  fi

  if [ -n "$mongo_cmd" ]; then
    [ ! -e "$cmd_injected" ] || fail "MONGO_CMD was shell-interpreted"
    assert_file_exists "$work/tmp/mongo/status.txt"
    return 0
  fi

  [ "$rc" -eq 0 ] || fail "mongo-status exit $rc: $(cat "$work/run.out")"
  [ ! -e "$injected" ] || fail "standard password was shell-interpreted"
  [ ! -e "$injected_bt" ] || fail "standard password backticks were shell-interpreted"
  [ ! -e "$tls_injected" ] || fail "TLS password was shell-interpreted"
  for f in rs-status.json rs-conf.json replication-info.txt db-collection-sizes.txt disk-usage.txt; do
    assert_file_exists "$work/tmp/mongo/$f"
  done

  if [ "$tls" = "1" ]; then
    assert_not_grep "$work/kubectl-args.log" "$password"
    assert_file_absent "$work/kubectl-stdin.log"
    if [ -e "$work/secret-calls.log" ]; then
      fail "TLS mode should not fetch spectromongosecret"
    fi
    assert_grep_exact "$work/mongo-args.log" "ARG:$password"
    assert_grep_exact "$work/mongo-args.log" "ARG:--tls"
    assert_grep_exact "$work/mongo-args.log" "ARG:--tlsCAFile"
    assert_grep_exact "$work/mongo-args.log" "ARG:/var/mongodb/tls/ca.crt"
    assert_grep_exact "$work/mongo-args.log" "ARG:--username"
    assert_grep_exact "$work/mongo-args.log" "ARG:tlsuser"
  else
    assert_not_grep "$work/kubectl-args.log" "$password"
    assert_not_grep "$work/kubectl-args.log" "bash -c"
    assert_grep_exact "$work/kubectl-stdin.log" "$password"
    assert_grep_exact "$work/mongo-args.log" "ARG:$password"
    assert_grep_exact "$work/mongo-args.log" "ARG:--authenticationDatabase"
    assert_grep_exact "$work/mongo-args.log" "ARG:admin"
  fi

  rm -rf "$work"
  return 0
}

run_suite() {
  local script="$1"
  local suite
  suite=$(basename "$script")
  local failures=0

  # Standard EC password with shell metacharacters, plus replica-set fallback.
  if ! ( run_case "$script" standard 0 "T3STPASS'; touch PLACEHOLDER/injected #" 1 ); then
    echo "FAIL [$suite]: standard password/injection case"
    failures=$((failures + 1))
  fi

  # PS-4047 POC pattern: unquoted shell command separator in password.
  if ! ( run_case "$script" raw_semicolon 0 "T3STPASS; touch PLACEHOLDER/injected #" 1 ); then
    echo "FAIL [$suite]: password semicolon-injection case"
    failures=$((failures + 1))
  fi

  # Command substitution/backticks/quotes in password must stay argv data only.
  if ! ( run_case "$script" standard_subshell 0 "T3STPASS\$(touch PLACEHOLDER/injected)\`touch PLACEHOLDER/injected_bt\`\"'\\\\ #" 1 ); then
    echo "FAIL [$suite]: password command-substitution case"
    failures=$((failures + 1))
  fi

  # TLS EC credentials from pod env with shell metacharacters.
  if ! ( run_case "$script" tls 1 "TLSPASS'; touch PLACEHOLDER/tls_injected #" 1 ); then
    echo "FAIL [$suite]: TLS env credentials case"
    failures=$((failures + 1))
  fi

  # Malicious MONGO_CMD must not be shell-interpreted.
  if ! ( run_case "$script" malicious 0 "unused" 0 "fake-mongosh; touch PLACEHOLDER/cmd_injected" ); then
    echo "FAIL [$suite]: malicious MONGO_CMD case"
    failures=$((failures + 1))
  fi

  # Missing TLS credentials must fail safely without leaking or injecting.
  if ! ( run_case "$script" tls_missing 1 "unused" 0 "" 1 ); then
    echo "FAIL [$suite]: missing TLS credentials case"
    failures=$((failures + 1))
  fi

  if [ "$failures" -eq 0 ]; then
    echo "PASS [$suite]"
    return 0
  fi
  echo "FAIL [$suite]: $failures case(s) failed"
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

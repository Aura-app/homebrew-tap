#!/usr/bin/env bash
# The harness intentionally supplies globals and mock functions to sourced code.
# shellcheck disable=SC1091,SC2016,SC2034,SC2329
set -euo pipefail

TEST_DIR="$(
  cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1
  pwd
)"
REPO_ROOT="$(cd -- "$TEST_DIR/.." >/dev/null 2>&1 && pwd)"
DB_TUNNEL_SCRIPT="$REPO_ROOT/packages/db-tunnel/bin/db-tunnel"

# shellcheck source=../packages/db-tunnel/bin/db-tunnel
source "$DB_TUNNEL_SCRIPT"

TEST_TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/db-tunnel-doctor-test.XXXXXX")"
CAPTURE_DIR="$TEST_TEMP_DIR/capture"
FAKE_BIN="$TEST_TEMP_DIR/bin"
SLEEP_EXECUTABLE="$(command -v sleep)"
ORIGINAL_PATH="$PATH"
mkdir -p "$CAPTURE_DIR" "$FAKE_BIN" "$TEST_TEMP_DIR/tmp"

cleanup_test() {
  rm -rf -- "$TEST_TEMP_DIR"
}
trap cleanup_test EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  if [[ "$1" != *"$2"* ]]; then
    printf '%s\n' "$1" >&2
    fail "$3 (missing '$2')"
  fi
}

assert_not_contains() {
  if [[ "$1" == *"$2"* ]]; then
    printf '%s\n' "$1" >&2
    fail "$3 (unexpected '$2')"
  fi
}

cat > "$FAKE_BIN/aws" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  --version) echo "aws-cli/2.0.0 Python/3" ;;
  *get-caller-identity*)
    [[ -z "${FAKE_AWS_SIGNED_OUT:-}" ]] || exit 255
    echo "arn:aws:iam::123456789012:user/Jane"
    ;;
  *) exit 1 ;;
esac
EOF

cat > "$FAKE_BIN/db-auth-token" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--print-user*) echo "jane" ;;
  *) echo "synthetic-token" ;;
esac
EOF

# Records each connection, and fails writes when FAKE_PSQL_WRITE_ERROR is set.
cat > "$FAKE_BIN/psql" <<'EOF'
#!/usr/bin/env bash
sql="$(cat)"
printf '%s|%s\n' "${!#}" "$PGPASSWORD" >> "$CAPTURE_DIR/psql.calls"
if [[ -n "${FAKE_PSQL_LOGIN_ERROR:-}" ]]; then
  echo "psql: error: $FAKE_PSQL_LOGIN_ERROR" >&2
  exit 2
fi
if [[ "$sql" == *"CREATE TEMPORARY TABLE"* ]]; then
  printf '%s\n' "$sql" > "$CAPTURE_DIR/write.sql"
  if [[ -n "${FAKE_PSQL_WRITE_ERROR:-}" ]]; then
    echo "psql:<stdin>:2: ERROR:  $FAKE_PSQL_WRITE_ERROR" >&2
    exit 3
  fi
  echo 1
else
  echo "jane on devtest, PostgreSQL 16.4, read-write"
fi
EOF

for tool in brew session-manager-plugin; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/$tool"
done
chmod +x "$FAKE_BIN"/*

export CAPTURE_DIR
PATH="$FAKE_BIN:$ORIGINAL_PATH"
TMPDIR="$TEST_TEMP_DIR/tmp"
CONFIG_FILE="$REPO_ROOT/packages/db-tunnel/share/db-tunnels.json"
DB_AUTH_TOKEN_COMMAND="$FAKE_BIN/db-auth-token"
unset PGUSER DB_AUTH_TOKEN_DB_USER DB_TUNNEL_DB_USER

uname() {
  if [[ "${1:-}" == "-s" ]]; then echo Darwin; else echo "Darwin arm64"; fi
}

find_psql() {
  printf '%s\n' "$FAKE_BIN/psql"
}

# Nothing listens locally, so every spare port looks free, and the tunnel
# counts as open once it has started.
port_is_open() {
  [[ -n "$TUNNEL_PID" ]] && kill -0 "$TUNNEL_PID" 2>/dev/null
}

probe_tunnel() {
  [[ -z "${FAKE_PROBE_FAILS:-}" ]]
}

start_tunnel_session() {
  printf '%s\n' "$*" >> "$CAPTURE_DIR/sessions"
  exec "$SLEEP_EXECUTABLE" 30
}

reset_capture() {
  rm -f -- "$CAPTURE_DIR"/*
}

assert_no_tunnel_left() {
  [[ -z "$TUNNEL_PID" ]] || fail "doctor should stop each tunnel it opens"
  if pgrep -f "$SLEEP_EXECUTABLE 30" >/dev/null 2>&1; then
    fail "a fake tunnel process was left running"
  fi
}

test_environment_tests_reader_and_writer() {
  local output

  reset_capture
  output="$(doctor dev 2>&1)" || fail "doctor dev should pass: $output"

  assert_contains "$output" "  dev (devtest via dev-test-rds-iam-proxy-read-only" "the reader should be tested"
  assert_contains "$output" "  dev-writer (devtest via dev-test-rds-iam-proxy.proxy" "the writer should be tested"
  assert_contains "$output" "✔ logged in and ran a query (jane on devtest, PostgreSQL 16.4, read-write)" "the query result should be shown"
  assert_contains "$output" "✔ wrote to a temporary table and rolled it back" "the writer should be write-tested"
  assert_contains "$output" "Everything works, all the way to the database." "success should be summarised"
  [[ "$(grep -c 'CREATE TEMPORARY' "$CAPTURE_DIR/write.sql")" == "1" ]] || fail "only the writer should be write-tested"
  grep -q '^ROLLBACK;$' "$CAPTURE_DIR/write.sql" || fail "the write test should roll back"
  [[ "$(wc -l < "$CAPTURE_DIR/sessions" | tr -d ' ')" == "2" ]] || fail "one tunnel per tunnel name should be opened"
  grep -q ' 5432 25432$' "$CAPTURE_DIR/sessions" || fail "doctor should use a spare port, not the tunnel's own"
  grep -q 'user=jane sslmode=require' "$CAPTURE_DIR/psql.calls" || fail "psql should log in as the database user with SSL"
  grep -q '|synthetic-token$' "$CAPTURE_DIR/psql.calls" || fail "psql should use the IAM token as its password"
  [[ -z "$(ls "$TMPDIR")" ]] || fail "doctor should remove its temporary files"
  assert_no_tunnel_left
}

test_single_tunnel() {
  local output

  reset_capture
  output="$(doctor staging-writer 2>&1)" || fail "doctor staging-writer should pass: $output"
  assert_contains "$output" "  staging-writer (staging" "the named tunnel should be tested"
  assert_not_contains "$output" "  staging (staging" "only the named tunnel should be tested"
  assert_no_tunnel_left
}

test_without_environment_only_checks_setup() {
  local output

  reset_capture
  output="$(doctor 2>&1)" || fail "plain doctor should pass: $output"
  assert_contains "$output" "run
'db-tunnel doctor dev'" "plain doctor should suggest testing an environment"
  [[ ! -e "$CAPTURE_DIR/sessions" ]] || fail "plain doctor should not open tunnels"
}

test_unknown_environment() {
  local output

  if output="$(doctor nowhere 2>&1)"; then
    fail "an unknown environment should fail"
  fi
  assert_contains "$output" "Unknown environment or tunnel: nowhere" "the bad name should be reported"
}

test_write_failure() {
  local output

  reset_capture
  if output="$(FAKE_PSQL_WRITE_ERROR="cannot execute CREATE TABLE in a read-only transaction" doctor production-writer 2>&1)"; then
    fail "a failed write should fail doctor"
  fi
  assert_contains "$output" "✘ could not write: ERROR:  cannot execute CREATE TABLE in a read-only transaction" "the database error should be shown"
  assert_contains "$output" "this connection is read-only" "a read-only writer should be explained"
  assert_contains "$output" "1 problem(s) found." "the problem should be counted"
  assert_no_tunnel_left
}

test_login_failure() {
  local output

  reset_capture
  if output="$(FAKE_PSQL_LOGIN_ERROR='connection to server at "127.0.0.1", port 25432 failed: FATAL:  PAM authentication failed for user "jane"' doctor dev-writer 2>&1)"; then
    fail "a failed login should fail doctor"
  fi
  assert_contains "$output" "✘ could not log in as jane:" "the login failure should be reported"
  assert_contains "$output" "check that this role exists and has database access" "the login failure should be explained"
  assert_not_contains "$output" "wrote to a temporary table" "the write test should be skipped after a failed login"
  assert_no_tunnel_left
}

test_database_unreachable() {
  local output

  reset_capture
  if output="$(FAKE_PROBE_FAILS=1 doctor dev-writer 2>&1)"; then
    fail "an unreachable database should fail doctor"
  fi
  assert_contains "$output" "✔ tunnel opened" "the tunnel itself opened"
  assert_contains "$output" "✘ database did not answer through the tunnel" "the database failure should be reported"
  [[ ! -e "$CAPTURE_DIR/psql.calls" ]] || fail "psql should not run when the database does not answer"
  assert_no_tunnel_left
}

test_setup_problems_skip_connection_tests() {
  local output

  reset_capture
  if output="$(FAKE_AWS_SIGNED_OUT=1 doctor dev 2>&1)"; then
    fail "being signed out of AWS should fail doctor"
  fi

  assert_contains "$output" "Skipped testing dev until the problems above are fixed." "connection tests should wait for setup fixes"
  [[ ! -e "$CAPTURE_DIR/sessions" ]] || fail "no tunnel should open when setup is broken"
}

test_environment_tests_reader_and_writer
test_single_tunnel
test_without_environment_only_checks_setup
test_unknown_environment
test_write_failure
test_login_failure
test_database_unreachable
test_setup_problems_skip_connection_tests

echo "db-tunnel doctor tests passed"

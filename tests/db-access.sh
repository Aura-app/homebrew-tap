#!/usr/bin/env bash
# Exercises db-access add/view/remove against a local PostgreSQL with a fake
# AWS CLI and a fake db-tunnel that forwards to it. Needs a local server where
# the current user can create roles (PGHOST/PGPORT/PGUSER as usual).
set -euo pipefail

TEST_DIR="$(
  cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1
  pwd
)"
REPO_ROOT="$(cd -- "$TEST_DIR/.." >/dev/null 2>&1 && pwd)"
DB_ACCESS="$REPO_ROOT/packages/db-access/bin/db-access"

TEST_TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/db-access-test.XXXXXX")"
FAKE_BIN="$TEST_TEMP_DIR/bin"
FAKE_PKG="$TEST_TEMP_DIR/db-tunnel"
AWS_LOG="$TEST_TEMP_DIR/aws.log"
POLICY_DIR="$TEST_TEMP_DIR/policies"
ROLE_DIR="$TEST_TEMP_DIR/roles"
LOGIN_DIR="$TEST_TEMP_DIR/login"
ROLE="db_access_test_jane"
PG_ROLES="rds_iam cap_readonly cap_readwrite cap_admin"
ADMIN_ROLE="${PGUSER:-$(id -un)}"
mkdir -p "$FAKE_BIN" "$FAKE_PKG/bin" "$FAKE_PKG/share" "$POLICY_DIR" "$LOGIN_DIR" \
  "$ROLE_DIR/dev-proxy-role" "$ROLE_DIR/staging-proxy-role" "$ROLE_DIR/managed"

# The proxies' own roles already list a service user. Dev keeps its list in a
# managed policy that is at its 5-version limit; staging in an inline policy.
proxy_policy() {
  jq -n --arg r "arn:aws:rds-db:eu-west-1:123456789012:dbuser:$1/aura_api" \
    '{Version: "2012-10-17", Statement: [{Effect: "Allow", Action: ["rds-db:connect"], Resource: [$r]}]}'
}
proxy_policy cluster-DEV > "$ROLE_DIR/managed/dev-proxy-policy"
echo 5 > "$ROLE_DIR/managed/dev-proxy-policy.versions"
proxy_policy cluster-STAGING > "$ROLE_DIR/staging-proxy-role/service-connect"

psql_admin() {
  psql -X -q -A -t -v ON_ERROR_STOP=1 -d postgres "$@"
}

created_roles=""
cleanup_test() {
  local role
  psql_admin -c "drop role if exists $ROLE" >/dev/null 2>&1 || true
  for role in $created_roles; do
    psql_admin -c "drop role if exists $role" >/dev/null 2>&1 || true
  done
  rm -rf -- "$TEST_TEMP_DIR"
}
trap cleanup_test EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

for role in $PG_ROLES; do
  if [[ -z "$(psql_admin -c "select 1 from pg_roles where rolname = '$role'")" ]]; then
    psql_admin -c "create role $role"
    created_roles="$created_roles $role"
  fi
done

cat > "$FAKE_PKG/share/db-tunnels.json" <<EOF
{
  "tunnels": {
    "dev": { "profile": "default", "region": "eu-west-1", "target": "i-0test",
             "host": "dev-proxy-read-only.endpoint.proxy-x.eu-west-1.rds.amazonaws.com",
             "database": "postgres", "remotePort": 5432, "localPort": 15432 },
    "dev-writer": { "profile": "default", "region": "eu-west-1", "target": "i-0test",
                    "host": "dev-proxy.proxy-x.eu-west-1.rds.amazonaws.com",
                    "database": "postgres", "remotePort": 5432, "localPort": 15432 },
    "staging": { "profile": "default", "region": "eu-west-1", "target": "i-0stage",
                 "host": "staging-proxy-read-only.endpoint.proxy-x.eu-west-1.rds.amazonaws.com",
                 "database": "postgres", "remotePort": 5432, "localPort": 15433 },
    "staging-writer": { "profile": "default", "region": "eu-west-1", "target": "i-0stage",
                        "host": "staging-proxy.proxy-x.eu-west-1.rds.amazonaws.com",
                        "database": "postgres", "remotePort": 5432, "localPort": 15433 }
  }
}
EOF

# Forwards --local-port to the local server, like an SSM port-forward would.
cat > "$FAKE_PKG/bin/db-tunnel" <<'EOF'
#!/usr/bin/env bash
port="$4"
exec python3 - "$port" "${PGPORT:-5432}" <<'PY'
import socket, sys, threading
listen, target = int(sys.argv[1]), int(sys.argv[2])
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", listen))
server.listen()
def pipe(a, b):
    try:
        while data := a.recv(65536):
            b.sendall(data)
    except OSError:
        pass
    finally:
        b.close()
while True:
    client, _ = server.accept()
    upstream = socket.create_connection(("127.0.0.1", target))
    threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
    threading.Thread(target=pipe, args=(upstream, client), daemon=True).start()
PY
EOF

cat > "$FAKE_PKG/bin/db-auth-token" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${PGPASSWORD:-unused}"
EOF

# Stores inline policies as files and answers only the calls db-access makes.
cat > "$FAKE_BIN/aws" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$AWS_LOG"
args=" $* "
arg_after() {
  local want="$1" previous=""
  for arg in "${ARGS[@]}"; do
    [[ "$previous" == "$want" ]] && { printf '%s\n' "$arg"; return; }
    previous="$arg"
  done
}
ARGS=("$@")
case "$args" in
  *" sts get-caller-identity "*" Account "*) echo 123456789012 ;;
  *" sts get-caller-identity "*) echo "arn:aws:iam::123456789012:user/Admin" ;;
  *" iam list-users "*)
    if [[ -f "$POLICY_DIR/.user" ]]; then echo '["Admin", "Jane"]'; else echo '["Admin"]'; fi ;;
  *" iam create-user "*) touch "$POLICY_DIR/.user" ;;
  *" rds describe-db-proxies "*)
    env="$(arg_after --db-proxy-name | cut -d- -f1)"
    printf 'arn:aws:rds:eu-west-1:123456789012:db-proxy:prx-0%s\tarn:aws:iam::123456789012:role/service-role/%s-proxy-role\tIAM_AUTH\n' "$env" "$env" ;;
  *" rds describe-db-proxy-targets "*)
    env="$(arg_after --db-proxy-name | cut -d- -f1)"
    printf 'RDS_INSTANCE\t%s\nTRACKED_CLUSTER\t%s-cluster\n' "$env" "$env" ;;
  *" rds describe-db-clusters "*)
    echo "cluster-$(arg_after --db-cluster-identifier | cut -d- -f1 | tr '[:lower:]' '[:upper:]')" ;;
  *" iam list-role-policies "*) ls "$ROLE_DIR/$(arg_after --role-name)" | jq -R . | jq -s . ;;
  *" iam list-attached-role-policies "*)
    if [[ "$(arg_after --role-name)" == dev-proxy-role ]]; then
      echo '["arn:aws:iam::aws:policy/AmazonRDSReadOnlyAccess", "arn:aws:iam::123456789012:policy/dev-proxy-policy"]'
    else
      echo '[]'
    fi ;;
  *" iam get-role-policy "*) cat "$ROLE_DIR/$(arg_after --role-name)/$(arg_after --policy-name)" ;;
  *" iam put-role-policy "*)
    printf '%s' "$(arg_after --policy-document)" > "$ROLE_DIR/$(arg_after --role-name)/$(arg_after --policy-name)" ;;
  *" iam get-policy "*) echo v1 ;;
  *" iam get-policy-version "*) cat "$ROLE_DIR/managed/$(arg_after --policy-arn | cut -d/ -f2)" ;;
  *" iam list-policy-versions "*)
    count="$(cat "$ROLE_DIR/managed/$(arg_after --policy-arn | cut -d/ -f2).versions")"
    if [[ "$args" == *"length(Versions)"* ]]; then
      echo "$count"
    else
      echo '[{"VersionId": "v3", "CreateDate": "2026-03-01"}, {"VersionId": "v2", "CreateDate": "2026-02-01"}]'
    fi ;;
  *" iam delete-policy-version "*)
    file="$ROLE_DIR/managed/$(arg_after --policy-arn | cut -d/ -f2)"
    echo $(( $(cat "$file.versions") - 1 )) > "$file.versions" ;;
  *" iam create-policy-version "*)
    file="$ROLE_DIR/managed/$(arg_after --policy-arn | cut -d/ -f2)"
    (( $(cat "$file.versions") < 5 )) || { echo "LimitExceeded" >&2; exit 254; }
    echo $(( $(cat "$file.versions") + 1 )) > "$file.versions"
    printf '%s' "$(arg_after --policy-document)" > "$file" ;;
  *" iam get-login-profile "*)
    [[ -f "$LOGIN_DIR/password" ]] || { echo "NoSuchEntity" >&2; exit 254; }
    echo '{}' ;;
  *" iam create-login-profile "*)
    [[ "$args" == *" --password-reset-required "* ]] || { echo "password must be temporary" >&2; exit 1; }
    arg_after --password > "$LOGIN_DIR/password" ;;
  *" iam attach-user-policy "*) touch "$LOGIN_DIR/attached-$(arg_after --policy-arn | cut -d/ -f2)" ;;
  *" iam simulate-principal-policy "*" iam:ChangePassword "*)
    if [[ -f "$LOGIN_DIR/attached-IAMUserChangePassword" ]]; then echo allowed; else echo implicitDeny; fi ;;
  *" iam put-user-policy "*)
    printf '%s' "$(arg_after --policy-document)" > "$POLICY_DIR/$(arg_after --policy-name)" ;;
  *" iam get-user-policy "*)
    file="$POLICY_DIR/$(arg_after --policy-name)"
    [[ -f "$file" ]] || { echo "NoSuchEntity" >&2; exit 254; }
    cat "$file" ;;
  *" iam delete-user-policy "*)
    file="$POLICY_DIR/$(arg_after --policy-name)"
    [[ -f "$file" ]] || exit 254
    rm "$file" ;;
  *" iam simulate-principal-policy "*":role/"*)
    if cat "$ROLE_DIR"/*/* | grep -qF "\"$(arg_after --resource-arns)\""; then echo allowed; else echo implicitDeny; fi ;;
  *" iam simulate-principal-policy "*" signin:"*) echo allowed ;;
  *" iam simulate-principal-policy "*)
    if [[ -f "$POLICY_DIR/db-tunnel" ]]; then echo allowed; else echo implicitDeny; fi ;;
  *" iam list-access-keys "*) echo '[["AKIATEST", "2026-01-01"]]' ;;
  *" iam get-access-key-last-used "*) echo None ;;
  *" iam list-user-policies "*) ls "$POLICY_DIR" | jq -R . | jq -s . ;;
  *" iam list-attached-user-policies "*) echo '[]' ;;
  *" ssm describe-instance-information "*) echo Online ;;
  *) echo "fake aws: unexpected call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$FAKE_BIN/aws" "$FAKE_PKG/bin/db-tunnel" "$FAKE_PKG/bin/db-auth-token"

# A copy beside the fake package, which db-access finds as its checkout sibling.
TEST_DB_ACCESS="$TEST_TEMP_DIR/db-access/bin/db-access"
mkdir -p "$(dirname "$TEST_DB_ACCESS")"
cp "$DB_ACCESS" "$TEST_DB_ACCESS"

export AWS_LOG POLICY_DIR ROLE_DIR LOGIN_DIR
export PATH="$FAKE_BIN:/usr/bin:/bin:$(dirname "$(command -v psql)"):$(dirname "$(command -v jq)"):$(dirname "$(command -v python3)")"
export PGSSLMODE=disable
export DB_ACCESS_ADMIN_USER="$ADMIN_ROLE"

run() {
  "$TEST_DB_ACCESS" "$@" --db-role "$ROLE" 2>&1
}

role_state() {
  psql_admin -F'|' -c "
    select r.rolcanlogin,
           coalesce(string_agg(g.rolname, ',' order by g.rolname), '')
    from pg_roles r
    left join pg_auth_members m on m.member = r.oid
    left join pg_roles g on g.oid = m.roleid
    where r.rolname = '$ROLE'
    group by r.rolcanlogin"
}

output="$(run add jane --env dev --yes)" && fail "add should refuse an unknown IAM user without --create-iam-user"
[[ "$output" == *"--create-iam-user"* ]] || fail "add should suggest --create-iam-user, got: $output"

output="$(run add jane --env dev --create-iam-user --new-access-key --yes)" && fail "add should reject the removed --new-access-key"
grep -q "create-access-key" "$AWS_LOG" && fail "add must never create an access key"

output="$(run add jane --env dev --create-iam-user --console-password --yes)" || fail "add failed: $output"
[[ -f "$LOGIN_DIR/password" ]] || fail "add --console-password should create a temporary console password"
[[ "$output" == *"Password:   $(cat "$LOGIN_DIR/password")"* ]] || fail "add should print the password once: $output"
[[ "$output" == *"Account ID: 123456789012"* ]] || fail "add should print the account ID: $output"
[[ -f "$LOGIN_DIR/attached-IAMUserChangePassword" && -f "$LOGIN_DIR/attached-SignInLocalDevelopmentAccess" ]] ||
  fail "add --console-password should attach the policies a new user needs for 'aws login'"
[[ "$(role_state)" == "t|cap_readonly,rds_iam" ]] || fail "add should create a readonly IAM-auth role, got: $(role_state)"
jq -e --arg r "arn:aws:rds-db:eu-west-1:123456789012:dbuser:prx-0dev/$ROLE" \
  '.Statement[] | select(.Sid == "ConnectAsOwnDatabaseRole") | .Resource == [$r]' \
  "$POLICY_DIR/db-tunnel" >/dev/null || fail "policy should allow rds-db:connect as the role on the proxy"
jq -e '.Statement[] | select(.Sid == "PortForwardThroughTunnelHost")
       | .Condition.BoolIfExists["ssm:SessionDocumentAccessCheck"] == "true"' \
  "$POLICY_DIR/db-tunnel" >/dev/null || fail "StartSession should be limited to the port-forward document"

# The proxy's role must log in to the database as the person too (end-to-end IAM auth).
DEV_PROXY_POLICY="$ROLE_DIR/managed/dev-proxy-policy"
jq -e --arg r "arn:aws:rds-db:eu-west-1:123456789012:dbuser:cluster-DEV/$ROLE" \
  '[.Statement[0].Resource[] | select(endswith("/aura_api") or . == $r)] | length == 2' \
  "$DEV_PROXY_POLICY" >/dev/null || fail "add should append the role to the dev proxy policy: $(cat "$DEV_PROXY_POLICY")"
grep -q "delete-policy-version --policy-arn arn:aws:iam::123456789012:policy/dev-proxy-policy --version-id v2" "$AWS_LOG" ||
  fail "add should delete the oldest non-default version of a managed policy at its limit"
[[ "$output" == *"RDS proxy role dev-proxy-role can log in to the database as '$ROLE'"* ]] ||
  fail "add should report the proxy role change: $output"

versions_before="$(grep -c create-policy-version "$AWS_LOG")"
attaches_before="$(grep -c attach-user-policy "$AWS_LOG")"
output="$(run add jane --env dev --access readwrite --console-password --yes)" || fail "re-add failed: $output"
[[ "$(grep -c create-login-profile "$AWS_LOG")" == 1 ]] || fail "re-add should keep the existing console password"
[[ "$(grep -c attach-user-policy "$AWS_LOG")" == "$attaches_before" ]] ||
  fail "re-add should not attach policies IAM already allows"
[[ "$output" != *"Password:"* ]] || fail "re-add should not print a password: $output"
[[ "$(grep -c create-policy-version "$AWS_LOG")" == "$versions_before" ]] ||
  fail "re-add should leave a proxy policy that already lists the role alone"
[[ "$(role_state)" == "t|cap_readwrite,rds_iam" ]] || fail "re-add should switch access level, got: $(role_state)"

output="$(run view jane --env dev)" || fail "view should report no problems after add: $output"
[[ "$output" == *"db-tunnel covers dev and is current"* ]] || fail "view should recognise the current policy: $output"
[[ "$output" == *"the RDS proxy can log in to the database as '$ROLE'"* ]] || fail "view should check the proxy role: $output"
[[ "$output" == *"can sign the AWS CLI in with 'aws login'"* ]] || fail "view should check 'aws login': $output"

# An older per-environment policy is folded into the combined one when another environment is added.
mv "$POLICY_DIR/db-tunnel" "$POLICY_DIR/db-tunnel-dev"
output="$(run view jane --env dev)" && fail "view should flag an older per-environment policy"
[[ "$output" == *"older per-environment IAM policy db-tunnel-dev"* ]] || fail "view should name the older policy: $output"
output="$(run add jane --env staging --access readwrite --yes)" || fail "add staging failed: $output"
[[ ! -f "$POLICY_DIR/db-tunnel-dev" ]] || fail "add should delete the older per-environment policy"
jq -e '[.Statement[] | select(.Sid == "ConnectAsOwnDatabaseRole") | .Resource[]]
       | map(split(":")[-1] | split("/")[0]) == ["prx-0dev", "prx-0staging"]' \
  "$POLICY_DIR/db-tunnel" >/dev/null || fail "combined policy should cover dev and staging: $(cat "$POLICY_DIR/db-tunnel")"
jq -e '[.Statement[] | select(.Sid == "PortForwardThroughTunnelHost") | .Resource[]] | length == 3' \
  "$POLICY_DIR/db-tunnel" >/dev/null || fail "StartSession should list both hosts and the document once"
jq -e --arg r "arn:aws:rds-db:eu-west-1:123456789012:dbuser:cluster-STAGING/$ROLE" \
  '.Statement[0].Resource | index($r) != null and length == 2' \
  "$ROLE_DIR/staging-proxy-role/service-connect" >/dev/null || fail "add should append the role to the inline staging proxy policy"
output="$(run view jane --env dev,staging)" || fail "view should report no problems after merging: $output"

# Other inline policies count towards IAM's 2048-character limit; add must stop before changing anything.
jq -n --arg pad "$(printf 'x%.0s' $(seq 1 1500))" \
  '{Version: "2012-10-17", Statement: [{Effect: "Allow", Action: "s3:GetObject", Resource: ("arn:aws:s3:::" + $pad)}]}' \
  > "$POLICY_DIR/unrelated"
cp "$POLICY_DIR/db-tunnel" "$TEST_TEMP_DIR/before"
output="$(run add jane --env dev --access readwrite --yes)" && fail "add should refuse a policy that does not fit"
[[ "$output" == *"would not fit"* && "$output" == *"unrelated:"* ]] || fail "add should explain the limit: $output"
cmp -s "$POLICY_DIR/db-tunnel" "$TEST_TEMP_DIR/before" || fail "a refused add should leave the policy alone"
rm "$POLICY_DIR/unrelated"

output="$(run remove jane --env staging --yes)" || fail "remove staging failed: $output"
jq -e '[.Statement[] | select(.Sid == "ConnectAsOwnDatabaseRole") | .Resource[]] | length == 1' \
  "$POLICY_DIR/db-tunnel" >/dev/null || fail "remove staging should keep dev in the policy"
jq -e '.Statement[0].Resource | length == 1 and (.[0] | endswith("/aura_api"))' \
  "$ROLE_DIR/staging-proxy-role/service-connect" >/dev/null || fail "remove staging should take the role out of the proxy policy only"

output="$(run remove jane --env dev --yes)" || fail "remove failed: $output"
[[ "$(role_state)" == "f|" ]] || fail "remove should disable the role and drop memberships, got: $(role_state)"
[[ ! -f "$POLICY_DIR/db-tunnel" ]] || fail "removing the last environment should delete the IAM policy"

output="$(run view jane --env dev)" && fail "view should report problems after remove"
[[ "$output" == *"NOLOGIN"* ]] || fail "view should flag the disabled role: $output"
[[ "$output" == *"cannot log in to the database as '$ROLE'"* ]] || fail "view should flag the proxy role after remove: $output"

echo "db-access tests passed"

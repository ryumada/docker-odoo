#!/usr/bin/env bash
set -o pipefail
# Category: Test
# Description: scripts/read-drill-reports.sh, the read-only helper Deployment Control runs (with sudo) to collect a
#              deployment's drill reports: one JSON document (schema 1), only the drill keys of the .env, only
#              this deployment's reports, what is in effect for the settings left empty ("effective", from
#              scripts/lib/drill_defaults.sh), no arguments accepted, and (when run as root) read as the
#              deployment owner, never as root.
# Usage: ./tests/test_read_drill_reports.sh
# Dependencies: bash, python3
#
# Safe on a real machine: a copy of the script runs inside one mktemp folder; the real .env, ~/.odoo-validator
# and /etc are never read for this test's answers. As root, the copy's folder is given to 'nobody' (only inside
# the mktemp folder) to check the owner switch.

readonly C_RESET="\033[0m" C_PASS="\033[0;32m" C_FAIL="\033[0;31m" C_SKIP="\033[1;33m" C_INFO="\033[0;34m"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
passed=0 failed=0 skipped=0
pass() { echo -e "${C_PASS}  [PASS] $1${C_RESET}"; passed=$((passed + 1)); }
fail() { echo -e "${C_FAIL}  [FAIL] $1${C_RESET}"; failed=$((failed + 1)); }
skip() { echo -e "${C_SKIP}  [SKIP] $1: $2${C_RESET}"; skipped=$((skipped + 1)); }
section() { echo -e "${C_INFO}== $1 ==${C_RESET}"; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi; }
command -v python3 >/dev/null 2>&1 || { echo "Missing dependency: python3" >&2; exit 3; }

T=$(mktemp -d "${TMPDIR:-/tmp}/test_read_drill_reports.XXXXXX") || exit 3
trap 'rm -rf "$T"' EXIT
DEP="$T/opt/my-dep"
HOME_DIR="$T/home"
REPORTS="$HOME_DIR/.odoo-validator/reports"
mkdir -p "$DEP/scripts" "$REPORTS"
cp "$REPO/scripts/read-drill-reports.sh" "$DEP/scripts/"
chmod 755 "$DEP/scripts/read-drill-reports.sh"
touch "$DEP/scripts/validate-snapshot-worker.sh"
cat > "$DEP/.env" <<'ENV'
DB_NAME=prod
ADMIN_PASSWD=top-secret-admin
DB_PASSWORD=top-secret-db
VALIDATOR_WORKER=true # on
VALIDATOR_MIN_INTERVAL_HOURS='12'
SNAPSHOT_REMOTE_HOST="10.0.0.2"
ENV
report() {
  # report FILE SERVICE RESULT STARTED [STAGES_JSON]
  printf '{"schema":1,"service":"%s","result":"%s","level":"boot","archive":"snapshot-%s.tar.zst","sha256":"%s","started_at":"%s","source":{"kind":"inbox"},"stages":%s}\n' \
    "$2" "$3" "$2" "$(printf 'a%.0s' $(seq 64))" "$4" "${5:-[]}" > "$REPORTS/$1"
}
report my-dep-1.json my-dep pass 2026-11-09T01:00:00Z
report my-dep-2.json my-dep fail 2026-11-08T01:00:00Z '[{"name":"database","status":"fail","details":{"message":"2 SQL errors"}},{"name":"boot","status":"warn","details":{"message":"ERROR line"}}]'
report other-1.json other pass 2026-11-09T02:00:00Z
ln -s "$REPORTS/my-dep-1.json" "$REPORTS/latest-my-dep.json"
echo '{nope' > "$REPORTS/garbage.json"
get() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$T/out" "$1" 2>&1; }

# ---------------------------------------------------------------------------------------------------
section "as the deployment owner"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2> "$T/err"
check_eq "exit 0" 0 "$?"
check_eq "schema 1, service from the folder name" "1 my-dep" "$(get "d['schema'], d['service']" | tr -d "(),'")"
check_eq "only this deployment's reports, oldest first, no symlink or garbage" "['my-dep-2.json', 'my-dep-1.json']" "$(get "[r['name'] for r in d['runs']]")"
check_eq "failed stage and warning summarised" "database 2 SQL errors 1" "$(get "d['runs'][0]['failed_stage'], d['runs'][0]['failed_message'], d['runs'][0]['warning_count']" | tr -d "(),'")"
check_eq "drill settings read like env_get" "{'VALIDATOR_WORKER': 'true', 'VALIDATOR_MIN_INTERVAL_HOURS': '12', 'SNAPSHOT_REMOTE_HOST': '10.0.0.2'}" "$(get "d['settings']")"
if grep -q 'top-secret\|DB_NAME\|prod' "$T/out"; then fail "no other .env value in the output"; else pass "no other .env value in the output"; fi
check_eq "worker script seen" "True" "$(get "d['worker_script']")"
check_eq "nothing on stderr" "" "$(cat "$T/err")"
check_eq "older docker-odoo (no drill_defaults.sh): effective is null" "None" "$(get "d['effective']")"

section "what is in effect for the settings left empty (scripts/lib/drill_defaults.sh)"
mkdir -p "$DEP/scripts/lib"; cp "$REPO/scripts/lib/drill_defaults.sh" "$DEP/scripts/lib/"
cp "$DEP/.env" "$T/env.saved"
printf 'ENABLE_SNAPSHOT=Y\nVALIDATOR_WORKER=\nSNAPSHOT_VALIDATOR_INBOX=\nSNAPSHOT_REMOTE_HOST=203.0.113.5\nDB_PASSWORD=top-secret-db\n' > "$DEP/.env"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "empty worker + snapshots on: on, automatic" "True True" "$(get "d['effective']['VALIDATOR_WORKER']['value'], d['effective']['VALIDATOR_WORKER']['auto']" | tr -d "(),")"
check_eq "empty inbox + Secondary VPS: on, automatic" "True True" "$(get "d['effective']['SNAPSHOT_VALIDATOR_INBOX']['value'], d['effective']['SNAPSHOT_VALIDATOR_INBOX']['auto']" | tr -d "(),")"
check_eq "with the reason" "True" "$(get "'Secondary VPS 203.0.113.5' in d['effective']['VALIDATOR_WORKER']['reason']")"
check_eq "and what empty would do (same here)" "True" "$(get "d['effective']['VALIDATOR_WORKER']['auto_value']")"
check_eq "ENABLE_SNAPSHOT is read (not a secret), the rest is not" "Y" "$(get "d['settings']['ENABLE_SNAPSHOT']")"
if grep -q 'top-secret' "$T/out"; then fail "still no other .env value in the output"; else pass "still no other .env value in the output"; fi
printf 'ENABLE_SNAPSHOT=Y\nVALIDATOR_WORKER=false\nSNAPSHOT_VALIDATOR_INBOX=\nSNAPSHOT_REMOTE_HOST=localhost\n' > "$DEP/.env"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "explicit false: off, not automatic" "False False" "$(get "d['effective']['VALIDATOR_WORKER']['value'], d['effective']['VALIDATOR_WORKER']['auto']" | tr -d "(),")"
check_eq "  while empty would be on (snapshots on)" "True" "$(get "d['effective']['VALIDATOR_WORKER']['auto_value']")"
check_eq "SNAPSHOT_REMOTE_HOST=localhost: inbox off" "False True" "$(get "d['effective']['SNAPSHOT_VALIDATOR_INBOX']['value'], d['effective']['SNAPSHOT_VALIDATOR_INBOX']['auto']" | tr -d "(),")"
cp "$T/env.saved" "$DEP/.env"

section "VALIDATOR_WORK_DIR moves the reports"
mkdir -p "$T/vwork/reports"
cp "$REPORTS/my-dep-1.json" "$T/vwork/reports/x.json"
echo "VALIDATOR_WORK_DIR=$T/vwork" >> "$DEP/.env"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "reports read from VALIDATOR_WORK_DIR/reports" "['x.json']" "$(get "[r['name'] for r in d['runs']]")"
sed -i '/^VALIDATOR_WORK_DIR=/d' "$DEP/.env"

section "called through a symlink (as sudo would see /opt/<svc>/scripts/...)"
mkdir -p "$T/bin"
ln -s "$DEP/scripts/read-drill-reports.sh" "$T/bin/read-drill-reports"
HOME="$HOME_DIR" "$T/bin/read-drill-reports" > "$T/out" 2>/dev/null
check_eq "still finds its deployment" "my-dep" "$(get "d['service']")"

section "arguments are refused (sudo allows it without arguments only)"
for args in "/etc" "--path /root" ""; do
  [ -z "$args" ] && args="''"
  out=$(HOME="$HOME_DIR" eval "\"$DEP/scripts/read-drill-reports.sh\" $args" 2>&1)
  rc=$?
  if [ "$rc" -eq 1 ] && [[ "$out" == *"takes no arguments"* ]] && [[ "$out" != *schema* ]]; then pass "refused: $args"; else fail "refused: $args (rc $rc: $out)"; fi
done

section "no .env, no reports yet"
mv "$DEP/.env" "$DEP/.env.moved"
HOME="$T/empty-home" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "env not readable, no runs, exit 0" "False 0 False" "$(get "d['env_readable'], len(d['runs']), d['reports_dir_exists']" | tr -d "(),'")"
check_eq "no status.json yet: snapshot_status is null" "None" "$(get "d.get('snapshot_status')")"
mv "$DEP/.env.moved" "$DEP/.env"

section "snapshot status.json (last run + Google Drive upload)"
mkdir -p "$HOME_DIR/.odoo-snapshots/my-dep"
cat > "$HOME_DIR/.odoo-snapshots/my-dep/status.json" <<'JSON'
{"schema": 1, "service": "my-dep", "last_run_at": "2026-12-16T04:00:00Z", "last_run_status": "success", "last_run_mode": "remote", "last_gdrive_upload_at": "2026-12-16T04:05:00Z", "last_gdrive_status": "success", "last_gdrive_file_id": "1AbCd"}
JSON
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "reads snapshot_status from ~/.odoo-snapshots/<svc>/status.json" "2026-12-16T04:00:00Z success 2026-12-16T04:05:00Z 1AbCd" \
  "$(get "d['snapshot_status']['last_run_at'], d['snapshot_status']['last_run_status'], d['snapshot_status']['last_gdrive_upload_at'], d['snapshot_status']['last_gdrive_file_id']" | tr -d "(),'")"

section "gdrive_set: whether Google Drive is set, never the token"
check_eq "no key, no token: False" "False" "$(get "d['gdrive_set']")"
echo 'GDRIVE_ACCESS_TOKEN=ya29.top-secret' >> "$DEP/.env"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "token set: True" "True" "$(get "d['gdrive_set']")"
if grep -q 'top-secret' "$T/out"; then fail "the token stays on the server"; else pass "the token stays on the server"; fi
sed -i '/^GDRIVE_ACCESS_TOKEN=/d' "$DEP/.env"
echo 'GDRIVE_SERVICE_ACCOUNT_KEY=.secrets/gdrive_sa.json' >> "$DEP/.env"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "key set: True" "True" "$(get "d['gdrive_set']")"
sed -i '/^GDRIVE_SERVICE_ACCOUNT_KEY=/d' "$DEP/.env"

section "registry: build mode, image and username, and only yes or no for the two keys"
check_eq "nothing set: empty and False" "('', '', '', False, False)" \
  "$(get "tuple(d['registry'][k] for k in ('build_mode', 'image_name', 'username', 'push_key_set', 'pull_key_set'))")"
printf '%s\n' 'DOCKER_BUILD_MODE=3' 'ODOO_IMAGE_NAME=ghcr.io/acme/odoo' 'DOCKER_PUSHPULL_USERNAME=acme-bot' \
  'DOCKER_PUSH_KEY=' 'DOCKER_PULL_KEY=ghp_top-secret' >> "$DEP/.env"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "production with a pull key" "('3', 'ghcr.io/acme/odoo', 'acme-bot', False, True)" \
  "$(get "tuple(d['registry'][k] for k in ('build_mode', 'image_name', 'username', 'push_key_set', 'pull_key_set'))")"
if grep -q 'top-secret' "$T/out"; then fail "the pull key stays on the server"; else pass "the pull key stays on the server"; fi
sed -i '/^DOCKER_/d; /^ODOO_IMAGE_NAME=/d' "$DEP/.env"

section "custom_files: name, size and time of the custom secret files, never the content"
secrets() { HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null; get "[(x['name'], x['exists'], x['size']) for x in d['custom_files']]"; }
check_eq "nothing set: empty list" "[]" "$(secrets)"
mkdir -p "$DEP/.secrets/folder"; printf 'top-secret' > "$DEP/.secrets/cert.p12"; chmod 000 "$DEP/.secrets/cert.p12"
echo 'CUSTOM_SECRETS_FILES= cert.p12, "gone.json" ,,folder,cert.p12,../.env,a.json # note' >> "$DEP/.env"
echo 'CUSTOM_SECRETS_FILES=second_line_is_not_read' >> "$DEP/.env"
check_eq "found, missing, a folder, and names setup.sh cannot use" \
  "[('cert.p12', True, 10), ('gone.json', False, None), ('folder', False, 4096), ('../.env', None, None), ('a.json # note', None, None)]" \
  "$(secrets | sed "s/('folder', False, [0-9]*)/('folder', False, 4096)/")"
check_eq "the time of the file" "$(stat -c %Y "$DEP/.secrets/cert.p12")" "$(get "d['custom_files'][0]['mtime']")"
if grep -q 'top-secret' "$T/out"; then fail "the content stays on the server"; else pass "the content stays on the server"; fi
sed -i '/^CUSTOM_SECRETS_FILES=/d' "$DEP/.env"; rm -rf "$DEP/.secrets"

section "recheck note of the drill worker (~/.odoo-validator/checks/<svc>.json)"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "no note yet: recheck is null" "None" "$(get "d['recheck']")"
mkdir -p "$HOME_DIR/.odoo-validator/checks"
printf '{"schema":1,"service":"my-dep","sha256":"%s","proven_result":"pass","proven_started_at":"2026-11-09T01:00:00Z","checked_at":"2026-11-10T02:47:00Z","source":"x"}\n' \
  "$(printf 'a%.0s' $(seq 64))" > "$HOME_DIR/.odoo-validator/checks/my-dep.json"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "the note is passed on" "2026-11-10T02:47:00Z pass 64" "$(get "d['recheck']['checked_at'], d['recheck']['proven_result'], len(d['recheck']['sha256'])" | tr -d "(),'")"
check_eq "the source text stays on the server" "False" "$(get "'source' in d['recheck']")"
printf '{"schema":1,"service":"other","sha256":"x","checked_at":"2026-11-10T02:47:00Z"}\n' > "$HOME_DIR/.odoo-validator/checks/my-dep.json"
HOME="$HOME_DIR" "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
check_eq "a note of another deployment is ignored" "None" "$(get "d['recheck']")"
rm -rf "$HOME_DIR/.odoo-validator/checks"

section "run as root for another owner: reads as that owner"
if [ "$(id -u)" -ne 0 ]; then
  skip "owner switch" "needs root (run the test with sudo)"
elif ! command -v sudo >/dev/null 2>&1 || ! id nobody >/dev/null 2>&1; then
  skip "owner switch" "needs sudo and the 'nobody' user"
else
  chmod 755 "$T" "$T/opt" "$T/home" "$HOME_DIR/.odoo-validator"
  mkdir -p "$T/vwork2/reports"; cp "$REPORTS/my-dep-1.json" "$T/vwork2/reports/as-owner.json"
  echo "VALIDATOR_WORK_DIR=$T/vwork2" >> "$DEP/.env"
  chown -R nobody "$DEP" "$T/vwork2"
  chmod 600 "$DEP/.env"
  chmod 700 "$T/vwork2"
  "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2> "$T/err"
  check_eq "exit 0" 0 "$?"
  check_eq "nobody could read its own .env and reports" "True ['as-owner.json']" "$(get "d['env_readable'], [r['name'] for r in d['runs']]" | tr -d "(),")"
  # a report only root can read is not read (the collector runs as the owner, not as root)
  install -m 600 -o root "$REPORTS/my-dep-1.json" "$T/vwork2/reports/root-only.json"
  "$DEP/scripts/read-drill-reports.sh" > "$T/out" 2>/dev/null
  check_eq "a root-only file is not read" "['as-owner.json']" "$(get "[r['name'] for r in d['runs']]")"
  chown -R "$(id -u)" "$DEP" "$T/vwork2"
fi

echo
echo "Passed: $passed  Failed: $failed  Skipped: $skipped"
[ "$failed" -eq 0 ]

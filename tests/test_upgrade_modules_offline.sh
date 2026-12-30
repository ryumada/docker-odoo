#!/usr/bin/env bash
set -e
# Category: Test
# Description: Behavioral tests for upgrade_modules_offline.sh and odoo-view-manager.sh with a mocked docker and sudo.
# Usage: ./tests/test_upgrade_modules_offline.sh
# Dependencies: bash, grep, git, mktemp

readonly TEST_COLOR_RESET="\033[0m"
readonly TEST_COLOR_SUCCESS="\033[0;32m"
readonly TEST_COLOR_FAIL="\033[0;31m"

REPO=$(dirname "$(dirname "$(readlink -f "$0")")")
WORK=$(mktemp -d /tmp/test_upgrade_offline_XXXXXX)
trap 'rm -rf "$WORK" /tmp/test-odoo-app-module-upgrade-*.log' EXIT

test_passed=0
test_failed=0
check() {
  local test_name="$1"
  shift
  if "$@"; then
    echo -e "${TEST_COLOR_SUCCESS}  [PASS] ${test_name}${TEST_COLOR_RESET}"
    test_passed=$((test_passed + 1))
  else
    echo -e "${TEST_COLOR_FAIL}  [FAIL] ${test_name}${TEST_COLOR_RESET}"
    sed 's/^/         /' "$WORK/out" "$WORK/calls" 2>/dev/null || true
    test_failed=$((test_failed + 1))
  fi
}
called() { grep -qF -- "$1" "$WORK/calls"; }
not_called() { ! called "$1"; }
printed() { grep -qF -- "$1" "$WORK/out"; }
exited() { [ "$RC" -eq "$1" ]; }

# --- Fake deployment and commands ---
APP="$WORK/test-odoo-app"
mkdir -p "$APP/.secrets" "$WORK/bin"
cp -r "$REPO/scripts" "$APP/"
git -C "$APP" init -q
touch "$APP/docker-compose.yml"
echo x > "$APP/.secrets/db_user"
echo x > "$APP/.secrets/db_password"
printf 'DB_HOST=db\nDB_NAME=mydb\n' > "$APP/.env"

cat > "$WORK/bin/sudo" <<'EOF_MOCK'
#!/usr/bin/env bash
while [[ "$1" == -* ]]; do [ "$1" = "-u" ] && shift; shift; done
exec "$@"
EOF_MOCK
cat > "$WORK/bin/id" <<'EOF_MOCK'
#!/usr/bin/env bash
echo 0
EOF_MOCK
cat > "$WORK/bin/docker" <<'EOF_MOCK'
#!/usr/bin/env bash
echo "docker $*" >> "$WORK/calls"
case "$*" in
  "ps -aq"*) echo "${MOCK_BUSY:-}" ;;
  *psql*pg_database*) echo 1 ;;
  *psql*)
    sql=$(cat)
    echo "$sql" >> "$WORK/calls"
    case "$sql" in
      *string_agg*) echo "${MOCK_MISSING:-}" ;;
      *"UPDATE ir_ui_view"*) echo "${MOCK_CHANGED:-1|t}" ;;
    esac
    ;;
  *" ps --status running --services") echo odoo ;;
  *" run --rm "*) echo "${MOCK_LOG:-2026-01-01 00:00:00,000 1 INFO mydb odoo: done}"; exit "${MOCK_RC:-0}" ;;
esac
EOF_MOCK
chmod +x "$WORK/bin/"*
export WORK PATH="$WORK/bin:$PATH"

run() {
  : > "$WORK/calls"
  RC=0
  "$APP/scripts/$1" "${@:2}" > "$WORK/out" 2>&1 < /dev/null || RC=$?
}

echo "upgrade_modules_offline.sh"
run upgrade_modules_offline.sh mydb sale,stock -y
check "Clean upgrade exits 0" exited 0
check "Stops Odoo first" called "stop odoo"
check "Upgrades in a one-off container" called "run --rm -T --name test-odoo-app-module-upgrade -e DEBUG=N odoo odoo-module-upgrade mydb --update=sale,stock"
check "Starts Odoo after a clean upgrade" called "up -d --no-build odoo"

run upgrade_modules_offline.sh mydb sale -y --no-start
check "--no-start leaves Odoo stopped" not_called "up -d"

MOCK_RC=255 run upgrade_modules_offline.sh mydb sale -y
check "Failed upgrade exits 1" exited 1
check "Failed upgrade leaves Odoo stopped" not_called "up -d"

MOCK_LOG="2026-01-01 00:00:00,000 1 ERROR mydb odoo: broken" run upgrade_modules_offline.sh mydb sale -y
check "An ERROR line with exit code 0 is a failure" exited 1
check "An ERROR line leaves Odoo stopped" not_called "up -d"

MOCK_MISSING=typo run upgrade_modules_offline.sh mydb sale,typo -y
check "Module that is not installed is refused" printed "Not installed on 'mydb': typo"
check "Refused module does not stop Odoo" not_called "stop odoo"

MOCK_BUSY=abc123 run upgrade_modules_offline.sh mydb sale -y
check "Second upgrade at the same time is refused" not_called "stop odoo"

run upgrade_modules_offline.sh mydb sale
check "Without -y and without an answer nothing is stopped" not_called "stop odoo"

for bad in "all" "sale;ls" "sale,ALL"; do
  run upgrade_modules_offline.sh mydb "$bad" -y
  check "Rejects module list '$bad'" not_called "stop odoo"
done

echo "DEPLOYMENT_LOCKED=Y" >> "$APP/.env"
run upgrade_modules_offline.sh mydb sale -y
check "Deployment lock is respected by the upgrade" not_called "stop odoo"
run odoo-view-manager.sh disable -y sale.view_order_form
check "Deployment lock is respected by the view manager" not_called "UPDATE ir_ui_view"
sed -i '/DEPLOYMENT_LOCKED/d' "$APP/.env"

echo "odoo-view-manager.sh"
run odoo-view-manager.sh disable -y sale.view_order_form
check "Disable updates the view" called "active=false"
check "Disable uses DB_NAME from .env" called "-d mydb"
check "Disable signals running workers" called "nextval('base_registry_signaling')"
check "Disable prints the command to enable again" printed "enable -d mydb sale.view_order_form"

run odoo-view-manager.sh enable -y -d other sale.view_order_form
check "Enable updates the view on the given database" called "-d other -q -v ON_ERROR_STOP=1 -v views=sale.view_order_form -tA -v active=true"

run odoo-view-manager.sh status sale.view_order_form
check "Status changes nothing" not_called "UPDATE ir_ui_view"

MOCK_MISSING=sale.nope run odoo-view-manager.sh disable -y sale.nope
check "Unknown view is refused" not_called "UPDATE ir_ui_view"

run odoo-view-manager.sh disable -y "sale.x';--"
check "Rejects an invalid external ID" exited 1

echo "Registration"
for name in upgrade_modules_offline odoo-view-manager; do
  check "install_sudoers.sh registers $name" grep -qF "\"$name\"" "$REPO/scripts/installer/install_sudoers.sh"
  check "$name.sh is not git-ignored" bash -c "! git -C '$REPO' check-ignore -q 'scripts/$name.sh'"
done

echo ""
echo "Summary: $test_passed passed, $test_failed failed."
[ "$test_failed" -eq 0 ]

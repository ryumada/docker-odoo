#!/usr/bin/env bash
set -e
# Category: Utility
# Description: Stops Odoo, upgrades modules in a one-off container, then starts Odoo again if the upgrade is clean.
# Usage: ./scripts/upgrade_modules_offline.sh <DB_NAME> <MODULES> [--no-start] [-y|--yes]
# Dependencies: bash, docker, sudo, git, psql

# Why offline: upgrading inside the running container (upgrade_modules.sh) competes with live
# workers and crons for table locks, and can fail with "canceling statement due to lock timeout".

CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$CURRENT_DIR")
SERVICE_NAME=$(basename "$PATH_TO_ODOO")
COMPOSE_FILE="$PATH_TO_ODOO/docker-compose.yml"
UPGRADE_CONTAINER="${SERVICE_NAME}-module-upgrade"
START_COMMAND="sudo docker compose -f $COMPOSE_FILE up -d --no-build odoo"

# --- Logging Functions & Colors ---
readonly COLOR_RESET="\033[0m"
readonly COLOR_INFO="\033[0;34m"
readonly COLOR_SUCCESS="\033[0;32m"
readonly COLOR_WARN="\033[1;33m"
readonly COLOR_ERROR="\033[0;31m"

log() {
  local color="$1"
  local emoji="$2"
  local message="$3"
  echo -e "${color}[$(date +"%Y-%m-%d %H:%M:%S")] ${emoji} ${message}${COLOR_RESET}"
}

log_info() { log "${COLOR_INFO}" "ℹ️" "$1"; }
log_success() { log "${COLOR_SUCCESS}" "✅" "$1"; }
log_warn() { log "${COLOR_WARN}" "⚠️" "$1"; }
log_error() { log "${COLOR_ERROR}" "❌" "$1" >&2; }

show_help() {
  cat << EOF_HELP
Usage: sudo $0 <DB_NAME> <MODULES> [--no-start] [-y|--yes]

  DB_NAME      Target Odoo database name
  MODULES      Comma-separated technical names of INSTALLED modules (e.g. sale,stock)

Options:
  --no-start   Leave Odoo stopped after a clean upgrade
  -y, --yes    Skip the confirmation prompt
  -h, --help   Show this help message

Odoo is unavailable to users during the upgrade. If the upgrade fails or logs an
ERROR or CRITICAL line, Odoo stays stopped so you can check the log first.
EOF_HELP
}

fail() {
  log_error "$1"
  exit 1
}

compose() {
  docker compose -f "$COMPOSE_FILE" "$@"
}

NO_START=false
ASSUME_YES=false
POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --no-start) NO_START=true ;;
    -y|--yes) ASSUME_YES=true ;;
    -h|--help) show_help; exit 0 ;;
    -*) fail "Unknown option: $arg" ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done

if [ "${#POSITIONAL[@]}" -ne 2 ]; then
  show_help
  fail "Expected 2 arguments (DB_NAME and MODULES), got ${#POSITIONAL[@]}. Do not put spaces between module names."
fi
TARGET_DB="${POSITIONAL[0]}"
MODULES="${POSITIONAL[1]}"

if [[ ! "$TARGET_DB" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
  fail "Invalid database name format: '$TARGET_DB'."
fi
if [[ ! "$MODULES" =~ ^[a-zA-Z0-9_]+(,[a-zA-Z0-9_]+)*$ ]]; then
  fail "Invalid module list: '$MODULES'. Use comma-separated technical names without spaces."
fi
if [[ ",${MODULES,,}," == *",all,"* ]]; then
  fail "Upgrading 'all' modules is not allowed. Please specify explicit technical module names."
fi

if [ "$(id -u)" -ne 0 ]; then
  exec sudo "$0" "$@"
fi

# shellcheck source=/dev/null
source "$CURRENT_DIR/lib/odoo_utils.sh"
# shellcheck source=/dev/null
source "$CURRENT_DIR/lib/psql_utils.sh"

# --- Checks. Everything that can be refused is refused here, before Odoo is stopped. ---
check_deployment_lock "$PATH_TO_ODOO/.env"
[ -f "$COMPOSE_FILE" ] || fail "docker-compose.yml not found at $COMPOSE_FILE."

if [ -n "$(docker ps -aq --filter "name=^/${UPGRADE_CONTAINER}$")" ]; then
  fail "Container '$UPGRADE_CONTAINER' already exists: another upgrade is running, or was interrupted. Check it with: docker logs $UPGRADE_CONTAINER"
fi

database_exists "$TARGET_DB" || fail "Database '$TARGET_DB' does not exist, or the database server cannot be reached."

# Odoo silently skips names it does not know or that are not installed, so check them first.
NOT_INSTALLED=$(run_psql -d "$TARGET_DB" -tA -v ON_ERROR_STOP=1 -v modules="$MODULES" <<'SQL'
SELECT string_agg(wanted.name, ', ' ORDER BY wanted.name)
  FROM unnest(string_to_array(:'modules', ',')) AS wanted(name)
  LEFT JOIN ir_module_module m ON m.name = wanted.name AND m.state IN ('installed', 'to upgrade')
 WHERE m.id IS NULL;
SQL
)
[ -z "$NOT_INSTALLED" ] || fail "Not installed on '$TARGET_DB': $NOT_INSTALLED. Nothing was stopped or upgraded."

WAS_RUNNING=false
if compose ps --status running --services 2>/dev/null | grep -qx "odoo"; then
  WAS_RUNNING=true
fi

log_info "Service  : $SERVICE_NAME (running: $WAS_RUNNING)"
log_info "Database : $TARGET_DB"
log_info "Modules  : $MODULES"
if [ "$ASSUME_YES" = false ]; then
  read -rp "Stop Odoo and upgrade these modules? Make sure you have a backup. [y/N]: " confirm || true
  case "$confirm" in
    y|Y|yes|YES) ;;
    *) log_info "Aborted. Nothing was changed."; exit 0 ;;
  esac
fi

# --- Upgrade ---
UPGRADE_LOG=$(mktemp "/tmp/${UPGRADE_CONTAINER}-$(date +%Y%m%d-%H%M%S)-XXXX.log")

on_interrupt() {
  trap - INT TERM
  echo ""
  docker stop "$UPGRADE_CONTAINER" >/dev/null 2>&1 || true
  log_error "Interrupted. Odoo is stopped and some modules may already be upgraded. Log: $UPGRADE_LOG"
  log_error "Run the upgrade again, or start Odoo with: $START_COMMAND"
  exit 130
}
trap on_interrupt INT TERM

log_info "Stopping Odoo..."
compose stop odoo

log_info "Upgrading modules in container '$UPGRADE_CONTAINER'..."
set +e
compose run --rm -T --name "$UPGRADE_CONTAINER" -e DEBUG=N odoo \
  odoo-module-upgrade "$TARGET_DB" --update="$MODULES" </dev/null 2>&1 | tee "$UPGRADE_LOG"
UPGRADE_EXIT=${PIPESTATUS[0]}
set -e
trap - INT TERM

# Odoo can log an error and still exit with 0, so check both.
ERROR_LINES=$(grep -E '^[0-9-]+ [0-9:,]+ [0-9]+ (ERROR|CRITICAL) ' "$UPGRADE_LOG" || true)
if [ "$UPGRADE_EXIT" -ne 0 ] || [ -n "$ERROR_LINES" ]; then
  log_error "The upgrade is not clean (exit code $UPGRADE_EXIT)."
  [ -z "$ERROR_LINES" ] || cut -c1-300 <<< "$ERROR_LINES" >&2
  log_error "Odoo stays stopped. Modules that loaded before the error are already upgraded."
  log_error "Full log: $UPGRADE_LOG"
  log_error "To start Odoo anyway: $START_COMMAND"
  exit 1
fi

log_success "Modules upgraded on '$TARGET_DB'. Full log: $UPGRADE_LOG"

if [ "$NO_START" = true ] || [ "$WAS_RUNNING" = false ]; then
  log_warn "Odoo is stopped. Start it with: $START_COMMAND"
  exit 0
fi

log_info "Starting Odoo..."
# "up", not "start": the container must use the same image and settings as the upgrade did.
compose up -d --no-build odoo
log_success "Odoo is started."

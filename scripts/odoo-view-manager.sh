#!/usr/bin/env bash
set -e
# Category: Utility
# Description: Shows, disables or enables Odoo views by external ID, directly in the database.
# Usage: ./scripts/odoo-view-manager.sh <status|disable|enable> [-d DB_NAME] [-y|--yes] <module.view_id>...
# Dependencies: bash, sudo, git, psql

# Works while Odoo is running or stopped, so it can switch off a view that breaks a module upgrade.

CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$CURRENT_DIR")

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
Usage: sudo $0 <status|disable|enable> [OPTIONS] <module.view_id>...

Commands:
  status       Show the views and whether they are active
  disable      Set the views to inactive
  enable       Set the views to active

Options:
  -d, --db <NAME>   Target database name (default: DB_NAME from .env)
  -y, --yes         Skip the confirmation prompt
  -h, --help        Show this help message

Example:
  sudo $0 disable -d Main hr_payroll_community.hr_contract_form_additional_allowance

Odoo does not validate the view when you enable it here: open the form afterwards.
EOF_HELP
}

fail() {
  log_error "$1"
  exit 1
}

ORIGINAL_ARGS=("$@")
TARGET_DB=""
ASSUME_YES=false
POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--db)
      [ -n "${2:-}" ] || fail "Option $1 requires a database name."
      TARGET_DB="$2"
      shift
      ;;
    -y|--yes) ASSUME_YES=true ;;
    -h|--help) show_help; exit 0 ;;
    -*) fail "Unknown option: $1" ;;
    *) POSITIONAL+=("$1") ;;
  esac
  shift
done

ACTION="${POSITIONAL[0]:-}"
VIEWS=("${POSITIONAL[@]:1}")
case "$ACTION" in
  status|disable|enable) ;;
  *) show_help; fail "Expected a command: status, disable or enable." ;;
esac
[ "${#VIEWS[@]}" -gt 0 ] || fail "Give at least one view as <module.view_id>."
for view in "${VIEWS[@]}"; do
  [[ "$view" =~ ^[a-zA-Z0-9_]+\.[a-zA-Z0-9_.-]+$ ]] || fail "Invalid view external ID: '$view'. Expected <module.view_id>."
done

if [ "$(id -u)" -ne 0 ]; then
  exec sudo "$0" "${ORIGINAL_ARGS[@]}"
fi

# shellcheck source=/dev/null
source "$CURRENT_DIR/lib/odoo_utils.sh"
# shellcheck source=/dev/null
source "$CURRENT_DIR/lib/psql_utils.sh"

[ "$ACTION" = "status" ] || check_deployment_lock "$PATH_TO_ODOO/.env"

[ -n "$TARGET_DB" ] || TARGET_DB=$(_read_env_var "$PATH_TO_ODOO/.env" "DB_NAME")
[ -n "$TARGET_DB" ] || fail "No database given and DB_NAME is empty in .env. Use -d <DB_NAME>."
[[ "$TARGET_DB" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail "Invalid database name format: '$TARGET_DB'."
database_exists "$TARGET_DB" || fail "Database '$TARGET_DB' does not exist, or the database server cannot be reached."

VIEW_LIST=$(IFS=','; echo "${VIEWS[*]}")

# Runs the SQL on stdin with the psql variable :views set to the comma-separated external IDs.
view_sql() {
  run_psql -d "$TARGET_DB" -q -v ON_ERROR_STOP=1 -v views="$VIEW_LIST" "$@"
}

show_views() {
  view_sql -P pager=off <<'SQL'
SELECT d.module || '.' || d.name AS external_id, v.id, v.model, v.mode, v.active
  FROM ir_model_data d
  JOIN ir_ui_view v ON v.id = d.res_id
 WHERE d.model = 'ir.ui.view'
   AND d.module || '.' || d.name = ANY (string_to_array(:'views', ','))
 ORDER BY 1;
SQL
}

MISSING=$(view_sql -tA <<'SQL'
SELECT string_agg(wanted.external_id, ', ')
  FROM unnest(string_to_array(:'views', ',')) AS wanted(external_id)
 WHERE NOT EXISTS (
   SELECT 1 FROM ir_model_data d JOIN ir_ui_view v ON v.id = d.res_id
    WHERE d.model = 'ir.ui.view' AND d.module || '.' || d.name = wanted.external_id);
SQL
)
[ -z "$MISSING" ] || fail "View not found on '$TARGET_DB': $MISSING. Nothing was changed."

log_info "Views on database '$TARGET_DB':"
show_views
[ "$ACTION" != "status" ] || exit 0

if [ "$ASSUME_YES" = false ]; then
  read -rp "Do you want to $ACTION the view(s) above on '$TARGET_DB'? [y/N]: " confirm || true
  case "$confirm" in
    y|Y|yes|YES) ;;
    *) log_info "Aborted. Nothing was changed."; exit 0 ;;
  esac
fi

ACTIVE=false
[ "$ACTION" = "disable" ] || ACTIVE=true

# The signal tells running Odoo workers to reload. They keep serving the cached view without it.
# Output: "<number of changed views>|<signaled: t/f>"
RESULT=$(view_sql -tA -v active="$ACTIVE" <<'SQL'
BEGIN;
WITH changed AS (
  UPDATE ir_ui_view v
     SET active = :'active'::boolean
    FROM ir_model_data d
   WHERE d.model = 'ir.ui.view' AND d.res_id = v.id
     AND d.module || '.' || d.name = ANY (string_to_array(:'views', ','))
     AND v.active IS DISTINCT FROM :'active'::boolean
  RETURNING v.id
)
SELECT count(*) AS changed_count, to_regclass('base_registry_signaling') IS NOT NULL AS can_signal
  FROM changed \gset
\if :can_signal
SELECT nextval('base_registry_signaling') AS signal \gset
\endif
COMMIT;
\echo :changed_count|:can_signal
SQL
)

CHANGED="${RESULT%%|*}"
if [ "$CHANGED" = "0" ]; then
  log_info "Nothing to change: the view(s) were already ${ACTION}d."
  exit 0
fi

show_views
log_success "$CHANGED view(s) ${ACTION}d on '$TARGET_DB'."
[ "${RESULT##*|}" = "t" ] || log_warn "This Odoo version could not be told to reload. Restart Odoo if it is running."
if [ "$ACTION" = "disable" ]; then
  log_warn "To enable again: sudo $0 enable -d $TARGET_DB ${VIEWS[*]}"
fi

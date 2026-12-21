#!/usr/bin/env bash
set -e
# Category: Utility
# Description: Reverses safe neutralization flags on an Odoo database (banner, parameter, recoverable IAP tokens).
# Usage: ./scripts/unneutralize-database.sh [-d DB_NAME] [--enable-mail] [--enable-fetchmail] [--dry-run] [--yes] [--no-reload]
# Dependencies: sudo, git, psql, docker

# Detect Repository Owner to run non-root commands as that user
CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$CURRENT_DIR")
SERVICE_NAME=$(basename "$PATH_TO_ODOO")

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
log_error() { log "${COLOR_ERROR}" "❌" "$1"; }

show_help() {
  cat << EOF
Usage: $(basename "$0") [OPTIONS]

Reverses deterministic neutralization changes on an Odoo database:
  - Sets ir_config_parameter 'database.is_neutralized' to 'False'
  - Deactivates ir_ui_view 'web.neutralize_banner'
  - Strips trailing '+disabled' from recoverable iap_account tokens (not 'dummy_value+disabled')

Does NOT auto-enable ir_cron or payment_provider/payment_acquirer because
their original active/enabled states are overwritten during neutralization.

Options:
  -d, --db, --dbname <NAME>   Target database name (default: DB_NAME from .env)
  --enable-mail               Also set ir_mail_server.active = true
  --enable-fetchmail          Also set fetchmail_server.active = true
  --dry-run                   Show what would change without modifying the DB
  --no-reload                 Skip Odoo registry reload
  -y, --yes                   Skip confirmation prompt
  -h, --help                  Show this help message
EOF
}

# Handle --help before elevating
for arg in "$@"; do
  if [ "$arg" = "-h" ] || [ "$arg" = "--help" ]; then
    show_help
    exit 0
  fi
done

# Self-elevate to root if not already
if [ "$(id -u)" -ne 0 ]; then
  exec sudo "$0" "$@"
fi

# Source common utilities
if [ -f "$PATH_TO_ODOO/scripts/lib/odoo_utils.sh" ]; then
  # shellcheck source=/dev/null
  source "$PATH_TO_ODOO/scripts/lib/odoo_utils.sh"
fi

function run_psql() {
  local env_file="${PSQL_ENV_FILE:-$PATH_TO_ODOO/.env}"
  local db_host
  db_host=$(_read_env_var "$env_file" "DB_HOST" || true)
  local has_db=false
  for arg in "$@"; do
    if [[ "$arg" == "-d" || "$arg" == -d* || "$arg" == "--dbname="* || "$arg" == "--dbname" ]]; then
      has_db=true
      break
    fi
  done
  local db_default=()
  if [ "$has_db" = false ]; then
    db_default=(-d postgres)
  fi
  if [ -n "$db_host" ] && [ "$db_host" != "localhost" ]; then
    local db_port db_user db_pass docker_net net
    db_port=$(_read_env_var "$env_file" "DB_PORT" || true)
    db_user=$(_read_env_var "$env_file" "ACTIVE_DB_USER" || true)
    [ -z "$db_user" ] && db_user=$(cat "$PATH_TO_ODOO/.secrets/db_user" 2>/dev/null || true)
    db_pass=$(cat "$PATH_TO_ODOO/.secrets/db_password" 2>/dev/null || true)
    docker_net=$(_read_env_var "$env_file" "DOCKER_NETWORK_MODE" || true)
    [ -z "$db_port" ] && db_port="5432"
    [ -z "$docker_net" ] && docker_net="host"
    net=$(echo "$docker_net" | cut -d "," -f 1)
    PGPASSWORD="$db_pass" docker run -i --rm --network="$net" -e PGPASSWORD postgres psql -h "$db_host" -p "$db_port" -U "$db_user" "${db_default[@]}" "$@"
  else
    sudo -u postgres psql "${db_default[@]}" "$@"
  fi
}

function main() {
  local env_file="$PATH_TO_ODOO/.env"
  local db_name=""
  local enable_mail=false
  local enable_fetchmail=false
  local dry_run=false
  local no_reload=false
  local assume_yes=false

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--db|--dbname)
        if [ -z "${2:-}" ]; then
          log_error "Option $1 requires a database name."
          exit 1
        fi
        db_name="$2"
        shift 2
        ;;
      --db=*|--dbname=*)
        db_name="${1#*=}"
        shift
        ;;
      --enable-mail)
        enable_mail=true
        shift
        ;;
      --enable-fetchmail)
        enable_fetchmail=true
        shift
        ;;
      --dry-run)
        dry_run=true
        shift
        ;;
      --no-reload)
        no_reload=true
        shift
        ;;
      -y|--yes)
        assume_yes=true
        shift
        ;;
      -h|--help)
        show_help
        exit 0
        ;;
      *)
        log_error "Unknown option: $1"
        show_help
        exit 1
        ;;
    esac
  done

  if [ -z "$db_name" ] && [ -f "$env_file" ]; then
    db_name=$(_read_env_var "$env_file" "DB_NAME" || true)
  fi

  if [ -z "$db_name" ]; then
    log_error "No database specified and DB_NAME is empty in .env. Use -d <DB_NAME>."
    exit 1
  fi

  if [[ ! "$db_name" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    log_error "Invalid database name: $db_name"
    exit 1
  fi

  log_info "Checking database '$db_name'..."
  if ! run_psql -tAc "SELECT 1 FROM pg_database WHERE datname = '$db_name';" | grep -qx "1"; then
    log_error "Database '$db_name' does not exist."
    exit 1
  fi

  log_info "Current neutralization status for '$db_name':"
  run_psql -d "$db_name" -c "
    SELECT 'database.is_neutralized' AS item, COALESCE(value, '<missing>') AS status
      FROM ir_config_parameter WHERE key = 'database.is_neutralized'
    UNION ALL
    SELECT 'web.neutralize_banner (active)', active::text
      FROM ir_ui_view WHERE key = 'web.neutralize_banner';
  "

  local lost_iap_count="0"
  if run_psql -d "$db_name" -tAc "SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='iap_account' AND column_name='account_token';" | grep -qx "1"; then
    lost_iap_count=$(run_psql -d "$db_name" -tAc "SELECT count(*) FROM iap_account WHERE account_token = 'dummy_value+disabled';" | tr -d '[:space:]')
  fi

  if [ "$dry_run" = true ]; then
    log_info "Dry run enabled. Planned changes:"
    log_info "  - Set database.is_neutralized = 'False'"
    log_info "  - Set web.neutralize_banner active = false"
    log_info "  - Strip '+disabled' from recoverable iap_account tokens"
    [ "$enable_mail" = true ] && log_info "  - Set ir_mail_server active = true"
    [ "$enable_fetchmail" = true ] && log_info "  - Set fetchmail_server active = true"
    [ "${lost_iap_count:-0}" -gt 0 ] && log_warn "$lost_iap_count IAP account token(s) were overwritten with 'dummy_value+disabled' and cannot be recovered."
    log_warn "Manual review still required: ir_cron, payment_provider/payment_acquirer."
    exit 0
  fi

  if [ "$assume_yes" = false ]; then
    read -rp "Proceed to un-neutralize database '$db_name' for $SERVICE_NAME? [y/N]: " confirm
    case "$confirm" in
      y|Y|yes|YES) ;;
      *)
        log_info "Aborted."
        exit 0
        ;;
    esac
  fi

  local mail_sql=""
  if [ "$enable_mail" = true ]; then
    mail_sql="UPDATE ir_mail_server SET active = true;"
  fi

  local fetchmail_sql=""
  if [ "$enable_fetchmail" = true ]; then
    fetchmail_sql="
      IF EXISTS (SELECT FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'fetchmail_server') THEN
        EXECUTE 'UPDATE fetchmail_server SET active = true';
      END IF;"
  fi

  local unneutralize_sql
  unneutralize_sql=$(cat << EOF
    UPDATE ir_config_parameter
    SET value = 'False'
    WHERE key = 'database.is_neutralized';

    $mail_sql

    DO \$\$
    BEGIN
      IF EXISTS (SELECT FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'ir_ui_view' AND column_name = 'active') THEN
        EXECUTE 'UPDATE ir_ui_view SET active = false WHERE key = ''web.neutralize_banner''';
      END IF;

      IF EXISTS (SELECT FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'iap_account' AND column_name = 'account_token') THEN
        EXECUTE 'UPDATE iap_account SET account_token = REGEXP_REPLACE(account_token, ''\+disabled$'', '''') WHERE account_token LIKE ''%+disabled'' AND account_token <> ''dummy_value+disabled''';
      END IF;

      $fetchmail_sql
    END \$\$;
EOF
)

  run_psql -d "$db_name" -v ON_ERROR_STOP=1 -c "$unneutralize_sql" >/dev/null
  log_success "Applied safe un-neutralize updates to '$db_name'."

  if [ "$no_reload" = false ] && declare -F trigger_registry_reload >/dev/null 2>&1; then
    trigger_registry_reload "$db_name" "$PATH_TO_ODOO" || log_warn "Restart Odoo container to clear view/parameter cache."
  fi

  echo ""
  log_warn "Manual follow-up required (original state is not stored by neutralization):"
  [ "$enable_mail" = false ] && log_warn "  - ir_mail_server: re-enable needed outgoing mail server(s) (or re-run with --enable-mail)"
  [ "$enable_fetchmail" = false ] && log_warn "  - fetchmail_server: re-enable needed incoming mail server(s) if used (or re-run with --enable-fetchmail)"
  log_warn "  - ir_cron: re-enable needed Scheduled Actions selectively in Odoo UI"
  log_warn "  - payment_provider / payment_acquirer: restore enabled/test state manually if used"
  if [ "${lost_iap_count:-0}" -gt 0 ]; then
    log_warn "  - iap_account: $lost_iap_count token(s) are 'dummy_value+disabled' and must be re-entered manually"
  fi
}

main "$@"

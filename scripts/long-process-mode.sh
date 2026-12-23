#!/usr/bin/env bash
set -e
# Category: Maintenance
# Description: Switches Odoo performance limits and restart cron jobs between normal and 48-hour long process modes.
# Usage: ./scripts/long-process-mode.sh [enable|disable|status]
# Dependencies: git, sed, sudo

# Detect Repository Owner to run non-root commands as that user
CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel)
SERVICE_NAME=$(basename "$PATH_TO_ODOO")
# cron ignores /etc/cron.d files whose name has any character outside
# [A-Za-z0-9_-] (e.g. a '.' in the service name), so cron file names use this.
CRON_SERVICE_NAME="${SERVICE_NAME//[^A-Za-z0-9_-]/_}"
REPOSITORY_OWNER=$(stat -c '%U' "$PATH_TO_ODOO")

# Paths
ENV_FILE="$PATH_TO_ODOO/.env"
BAK_ENV_FILE="$PATH_TO_ODOO/.env.long-process.bak"
UPDATE_CONFIG_SCRIPT="$PATH_TO_ODOO/scripts/update-odoo-config.sh"
CRON_DIR="/etc/cron.d"
CRON_DISABLED_DIR="/etc/cron.d/.disabled-by-long-process"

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

error_handler() {
  local exit_code=$1
  local line_no=$2
  local command_name=$3
  log_error "An error occurred on line $line_no."
  log_error "Exit Code: $exit_code"
  log_error "Command: $command_name"
  exit "$exit_code"
}

trap 'error_handler $? $LINENO "$BASH_COMMAND"' ERR

# Helper: set or update key=value in .env file
set_env_param() {
  local param="$1"
  local val="$2"
  if grep -q "^${param}=" "$ENV_FILE"; then
    sed -i "s|^${param}=.*|${param}=${val}|" "$ENV_FILE"
  else
    echo "${param}=${val}" >> "$ENV_FILE"
  fi
}

# Helper: read key value from a file
get_env_param() {
  local param="$1"
  local file="${2:-$ENV_FILE}"
  if [ -f "$file" ]; then
    grep "^${param}=" "$file" | cut -d'=' -f2- || true
  fi
}

# CRON_DISABLED_DIR is shared by every deployment on this VPS. Only this
# service's restart_<svc> cron is moved, plus the shared restart_postgres (a
# postgres restart also kills a long job). restart_postgres stays disabled while
# ANY deployment is in Long Process Mode: each one holds it with a marker file
# in POSTGRES_HOLDERS_DIR, and the last one to disable the mode restores it.
# All of it runs under a host-wide lock so parallel runs cannot interleave.
POSTGRES_RESTART_CRON="restart_postgres"
POSTGRES_HOLDERS_DIR="$CRON_DISABLED_DIR/.postgres-holders"
LONG_PROCESS_CRON_LOCK="/run/lock/depcon-long-process-cron.lock"

disable_restart_crons() {
  {
    if ! flock -w 60 9; then
      log_error "Timed out waiting for lock $LONG_PROCESS_CRON_LOCK."
      exit 1
    fi
    log_info "Disabling auto-restart cron files under $CRON_DIR..."
    sudo mkdir -p "$POSTGRES_HOLDERS_DIR"
    local cron_count=0 cron_name
    sudo touch "$POSTGRES_HOLDERS_DIR/$CRON_SERVICE_NAME"
    for cron_name in "restart_$CRON_SERVICE_NAME" "$POSTGRES_RESTART_CRON"; do
      if [ -f "$CRON_DIR/$cron_name" ]; then
        log_info "Moving $CRON_DIR/$cron_name to $CRON_DISABLED_DIR/"
        sudo mv -f "$CRON_DIR/$cron_name" "$CRON_DISABLED_DIR/"
        cron_count=$((cron_count + 1))
      fi
    done
    if [ "$cron_count" -eq 0 ]; then
      log_info "No restart cron files to disable in $CRON_DIR (already disabled or not installed)."
    else
      log_success "Disabled $cron_count restart cron file(s)."
    fi
  } 9>"$LONG_PROCESS_CRON_LOCK"
}

restore_restart_crons() {
  {
    if ! flock -w 60 9; then
      log_error "Timed out waiting for lock $LONG_PROCESS_CRON_LOCK."
      exit 1
    fi
    local cron_count=0
    if [ -f "$CRON_DISABLED_DIR/restart_$CRON_SERVICE_NAME" ]; then
      log_info "Restoring restart_$CRON_SERVICE_NAME to $CRON_DIR/"
      sudo mv -f "$CRON_DISABLED_DIR/restart_$CRON_SERVICE_NAME" "$CRON_DIR/"
      cron_count=$((cron_count + 1))
    fi
    sudo rm -f "$POSTGRES_HOLDERS_DIR/$CRON_SERVICE_NAME"
    if [ -f "$CRON_DISABLED_DIR/$POSTGRES_RESTART_CRON" ]; then
      local holders
      holders=$(ls -A "$POSTGRES_HOLDERS_DIR" 2>/dev/null | tr '\n' ' ')
      if [ -z "$holders" ]; then
        log_info "Restoring $POSTGRES_RESTART_CRON to $CRON_DIR/"
        sudo mv -f "$CRON_DISABLED_DIR/$POSTGRES_RESTART_CRON" "$CRON_DIR/"
        cron_count=$((cron_count + 1))
      else
        log_info "$POSTGRES_RESTART_CRON stays disabled: still in Long Process Mode: $holders"
      fi
    fi
    sudo rmdir "$POSTGRES_HOLDERS_DIR" 2>/dev/null || true
    sudo rmdir "$CRON_DISABLED_DIR" 2>/dev/null || true
    log_success "Restored $cron_count restart cron file(s)."
  } 9>"$LONG_PROCESS_CRON_LOCK"
}

enable_long_process_mode() {
  if [ -f "$BAK_ENV_FILE" ]; then
    log_warn "Long Process Mode is already ENABLED (backup file $BAK_ENV_FILE exists)."
    return 0
  fi

  if [ ! -f "$ENV_FILE" ]; then
    log_error "$ENV_FILE does not exist. Run setup.sh first."
    exit 1
  fi

  log_info "Enabling 48-Hour Long Process Mode for $SERVICE_NAME..."

  # 1. Backup current limit parameters
  log_info "Backing up current performance limit settings to $BAK_ENV_FILE..."
  {
    echo "LIMIT_TIME_CPU=$(get_env_param LIMIT_TIME_CPU)"
    echo "LIMIT_TIME_REAL=$(get_env_param LIMIT_TIME_REAL)"
    echo "LIMIT_TIME_REAL_CRON=$(get_env_param LIMIT_TIME_REAL_CRON)"
    echo "LIMIT_MEMORY_SOFT=$(get_env_param LIMIT_MEMORY_SOFT)"
    echo "LIMIT_MEMORY_HARD=$(get_env_param LIMIT_MEMORY_HARD)"
    echo "LIMIT_REQUEST=$(get_env_param LIMIT_REQUEST)"
    echo "TRANSIENT_AGE_LIMIT=$(get_env_param TRANSIENT_AGE_LIMIT)"
  } > "$BAK_ENV_FILE"
  chown "$REPOSITORY_OWNER":"$REPOSITORY_OWNER" "$BAK_ENV_FILE"

  # 2. Update .env with 48-hour mode limits
  log_info "Setting 48-hour performance limits in .env..."
  set_env_param "LIMIT_TIME_CPU" "172800"
  set_env_param "LIMIT_TIME_REAL" "172800"
  set_env_param "LIMIT_TIME_REAL_CRON" "0"
  set_env_param "LIMIT_MEMORY_SOFT" "0"
  set_env_param "LIMIT_MEMORY_HARD" "0"
  set_env_param "LIMIT_REQUEST" "99999999"
  set_env_param "TRANSIENT_AGE_LIMIT" "48.0"

  # 3. Update odoo.conf via update-odoo-config.sh
  if [ -f "$UPDATE_CONFIG_SCRIPT" ]; then
    log_info "Regenerating conf/odoo.conf..."
    "$UPDATE_CONFIG_SCRIPT"
  fi

  # 4. Disable restart cron scripts in /etc/cron.d/
  disable_restart_crons

  log_success "48-Hour Long Process Mode is now ENABLED."
  log_info "Remember to run './scripts/long-process-mode.sh disable' when finished."
}

disable_long_process_mode() {
  if [ ! -f "$BAK_ENV_FILE" ]; then
    log_warn "Long Process Mode is NOT enabled (backup file $BAK_ENV_FILE not found)."
    return 0
  fi

  log_info "Disabling Long Process Mode and restoring standard configuration for $SERVICE_NAME..."

  # 1. Restore performance limits from backup file
  log_info "Restoring performance limit settings from $BAK_ENV_FILE..."
  set_env_param "LIMIT_TIME_CPU" "$(get_env_param LIMIT_TIME_CPU "$BAK_ENV_FILE")"
  set_env_param "LIMIT_TIME_REAL" "$(get_env_param LIMIT_TIME_REAL "$BAK_ENV_FILE")"
  set_env_param "LIMIT_TIME_REAL_CRON" "$(get_env_param LIMIT_TIME_REAL_CRON "$BAK_ENV_FILE")"
  set_env_param "LIMIT_MEMORY_SOFT" "$(get_env_param LIMIT_MEMORY_SOFT "$BAK_ENV_FILE")"
  set_env_param "LIMIT_MEMORY_HARD" "$(get_env_param LIMIT_MEMORY_HARD "$BAK_ENV_FILE")"
  set_env_param "LIMIT_REQUEST" "$(get_env_param LIMIT_REQUEST "$BAK_ENV_FILE")"
  set_env_param "TRANSIENT_AGE_LIMIT" "$(get_env_param TRANSIENT_AGE_LIMIT "$BAK_ENV_FILE")"

  rm -f "$BAK_ENV_FILE"

  # 2. Update odoo.conf via update-odoo-config.sh
  if [ -f "$UPDATE_CONFIG_SCRIPT" ]; then
    log_info "Regenerating conf/odoo.conf with restored limits..."
    "$UPDATE_CONFIG_SCRIPT"
  fi

  # 3. Restore restart cron scripts to /etc/cron.d/
  restore_restart_crons

  log_success "Long Process Mode has been DISABLED. Standard configuration restored."
}

show_status() {
  echo "==============================================================================="
  echo " LONG PROCESS MODE STATUS FOR $SERVICE_NAME"
  echo "==============================================================================="

  if [ -f "$BAK_ENV_FILE" ]; then
    echo -e " Mode State      : ${COLOR_WARN}ENABLED (48-Hour Long Process Mode active)${COLOR_RESET}"
    echo -e " State File      : $BAK_ENV_FILE"
  else
    echo -e " Mode State      : ${COLOR_SUCCESS}DISABLED (Standard Production Limits active)${COLOR_RESET}"
  fi

  echo ""
  echo " Current Performance Limits (.env):"
  echo "  - LIMIT_TIME_CPU        : $(get_env_param LIMIT_TIME_CPU)"
  echo "  - LIMIT_TIME_REAL       : $(get_env_param LIMIT_TIME_REAL)"
  echo "  - LIMIT_TIME_REAL_CRON  : $(get_env_param LIMIT_TIME_REAL_CRON)"
  echo "  - LIMIT_MEMORY_SOFT     : $(get_env_param LIMIT_MEMORY_SOFT)"
  echo "  - LIMIT_MEMORY_HARD     : $(get_env_param LIMIT_MEMORY_HARD)"
  echo "  - LIMIT_REQUEST         : $(get_env_param LIMIT_REQUEST)"
  echo "  - TRANSIENT_AGE_LIMIT   : $(get_env_param TRANSIENT_AGE_LIMIT)"

  echo ""
  echo " Disabled Restart Cron Directory:"
  if [ -d "$CRON_DISABLED_DIR" ] && [ "$(ls -A "$CRON_DISABLED_DIR" 2>/dev/null)" ]; then
    ls -l "$CRON_DISABLED_DIR"
    if [ -d "$POSTGRES_HOLDERS_DIR" ] && [ "$(ls -A "$POSTGRES_HOLDERS_DIR" 2>/dev/null)" ]; then
      echo "  restart_postgres held disabled by: $(ls -A "$POSTGRES_HOLDERS_DIR" | tr '\n' ' ')"
    fi
  else
    echo "  (No disabled cron files)"
  fi
  echo "==============================================================================="
}

ACTION="${1:-status}"

case "$ACTION" in
  enable)
    enable_long_process_mode
    ;;
  disable)
    disable_long_process_mode
    ;;
  status)
    show_status
    ;;
  *)
    echo "Usage: $0 {enable|disable|status}"
    exit 1
    ;;
esac

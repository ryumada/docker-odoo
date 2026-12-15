#!/usr/bin/env bash
set -e
# Category: Config
# File: setup_nginx_site_conf.sh
# Description: Renders an nginx server block from a template in this directory and installs it as
#              /etc/nginx/sites-available/<domain>. The domain is asked for (or passed as the first
#              argument); PORT and GEVENT_PORT are read from the repository .env file, so the
#              rendered upstreams always match the ports this deployment actually listens on.
# Usage: ./nginx-configurations/setup_nginx_site_conf.sh [DOMAIN] [--template NAME] [--dry-run] [--yes] [--no-reload]
# Dependencies: sudo, sed, diff, nginx
# Maintainer: ryumada

# Detect Repository Owner to run non-root commands as that user
CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel)

# Configuration
# ENV_FILE can be overridden from the environment, which is mainly useful for testing this script.
ENV_FILE="${ENV_FILE:-$PATH_TO_ODOO/.env}"
TEMPLATE_DIR="$PATH_TO_ODOO/nginx-configurations"
SITES_AVAILABLE_DIR="/etc/nginx/sites-available"
SITES_ENABLED_DIR="/etc/nginx/sites-enabled"
BACKUP_DIR="/var/backups/nginx-sites"
MAX_BACKUPS=3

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
# ------------------------------------

# --- Argument parsing ---
DOMAIN=""
TEMPLATE_KEY="odoo"
DRY_RUN="false"
ASSUME_YES="false"
RELOAD="true"
# Only the localhost template uses $NGINX_HTTP_PORT, the port nginx itself listens on.
LISTEN_PORT="80"

usage() {
  cat << 'USAGE'
Usage: setup_nginx_site_conf.sh [DOMAIN] [options]

Options:
  --template NAME   Which template to render (default: odoo)
                      odoo      -> nginx_sites_available
                      with-api  -> nginx_sites_available-with_API
                      localhost -> nginx_sites_available-localhost
                      nodejs    -> nginx_sites_available_path_base_routing_nodejs
  --listen-port N   Port nginx listens on, for the localhost template only (default: 80)
  --dry-run         Render and show the diff only, install nothing
  --yes             Do not ask for confirmation before installing
  --no-reload       Install and run "nginx -t", but do not reload nginx
  -h, --help        Show this help
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --template)
      TEMPLATE_KEY="$2"
      shift 2
      ;;
    --template=*)
      TEMPLATE_KEY="${1#*=}"
      shift
      ;;
    --listen-port)
      LISTEN_PORT="$2"
      shift 2
      ;;
    --listen-port=*)
      LISTEN_PORT="${1#*=}"
      shift
      ;;
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    --yes|-y)
      ASSUME_YES="true"
      shift
      ;;
    --no-reload)
      RELOAD="false"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      log_error "Unknown option: $1"
      usage
      exit 1
      ;;
    *)
      if [ -n "$DOMAIN" ]; then
        log_error "Unexpected argument: $1"
        exit 1
      fi
      DOMAIN="$1"
      shift
      ;;
  esac
done

case "$TEMPLATE_KEY" in
  odoo)      TEMPLATE_FILE="$TEMPLATE_DIR/nginx_sites_available" ;;
  with-api)  TEMPLATE_FILE="$TEMPLATE_DIR/nginx_sites_available-with_API" ;;
  localhost) TEMPLATE_FILE="$TEMPLATE_DIR/nginx_sites_available-localhost" ;;
  nodejs)    TEMPLATE_FILE="$TEMPLATE_DIR/nginx_sites_available_path_base_routing_nodejs" ;;
  *)
    log_error "Unknown template: $TEMPLATE_KEY"
    usage
    exit 1
    ;;
esac

if [ ! -f "$TEMPLATE_FILE" ]; then
  log_error "Template not found: $TEMPLATE_FILE"
  exit 1
fi

# --- Domain ---
if [ -z "$DOMAIN" ]; then
  echo -n "Enter the domain for this deployment (e.g. erp.example.com): "
  read -r DOMAIN
fi

DOMAIN=$(echo "$DOMAIN" | xargs)

if [ -z "$DOMAIN" ]; then
  log_error "No domain given."
  exit 1
fi

if ! echo "$DOMAIN" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'; then
  log_error "Invalid domain: $DOMAIN (letters, digits, dots and hyphens only)."
  exit 1
fi

# --- Ports from .env ---
if [ ! -f "$ENV_FILE" ]; then
  log_error "Env file not found: $ENV_FILE"
  exit 1
fi

read_env_value() {
  local key="$1"
  grep "^${key}=" "$ENV_FILE" | tail -n 1 | cut -d "=" -f 2- | sed 's/^[[:space:]]*//g' | sed 's/[[:space:]]*$//g'
}

HTTP_PORT=$(read_env_value "PORT")
GEVENT_PORT=$(read_env_value "GEVENT_PORT")

if ! echo "$LISTEN_PORT" | grep -Eq '^[0-9]+$'; then
  log_error "--listen-port is not a number: $LISTEN_PORT"
  exit 1
fi

for pair in "PORT:$HTTP_PORT" "GEVENT_PORT:$GEVENT_PORT"; do
  key="${pair%%:*}"
  value="${pair#*:}"
  if [ -z "$value" ]; then
    log_error "$key is empty in $ENV_FILE."
    exit 1
  fi
  if ! echo "$value" | grep -Eq '^[0-9]+$'; then
    log_error "$key in $ENV_FILE is not a number: $value"
    exit 1
  fi
done

log_info "Domain:       $DOMAIN"
log_info "Template:     $TEMPLATE_KEY ($(basename "$TEMPLATE_FILE"))"
log_info "PORT:         $HTTP_PORT"
log_info "GEVENT_PORT:  $GEVENT_PORT"

# --- Render ---
TEMP_CONF=$(mktemp)
cleanup() {
  if [ -n "$TEMP_CONF" ] && [ -f "$TEMP_CONF" ]; then
    rm -f "$TEMP_CONF"
  fi
}
trap cleanup EXIT

# $DOMAIN is replaced textually, so $DOMAIN-im and $DOMAIN_static_cache become
# <domain>-im and <domain>_static_cache, matching setup_nginx_cache_conf.sh.
sed -e "s|\$DOMAIN|${DOMAIN}|g" \
    -e "s|\$HTTP_PORT|${HTTP_PORT}|g" \
    -e "s|\$GEVENT_PORT|${GEVENT_PORT}|g" \
    -e "s|\$NGINX_HTTP_PORT|${LISTEN_PORT}|g" \
    "$TEMPLATE_FILE" > "$TEMP_CONF"

# Every placeholder in these templates is written in upper case, while nginx's own variables
# ($host, $scheme, $http_upgrade) are lower case. Anything upper case left here is a placeholder
# this script does not know about, and nginx would read it as an undefined variable.
# shellcheck disable=SC2016
LEFTOVER=$(grep -ohE '\$[A-Z][A-Z0-9_]*' "$TEMP_CONF" | sort -u | tr '\n' ' ' || true)
if [ -n "$LEFTOVER" ]; then
  log_error "Unresolved placeholders after rendering: $LEFTOVER"
  log_error "Add them to this script before installing $(basename "$TEMPLATE_FILE")."
  exit 1
fi

# Warn when the rendered config needs cache zones that are not defined yet: nginx -t fails on an
# unknown keys_zone, and those zones are created by setup_nginx_cache_conf.sh.
if grep -q "proxy_cache " "$TEMP_CONF" && [ ! -f "/etc/nginx/conf.d/02-nginx-cache-${DOMAIN}.conf" ]; then
  log_warn "No /etc/nginx/conf.d/02-nginx-cache-${DOMAIN}.conf found."
  log_warn "This config uses proxy_cache zones. Run ./nginx-configurations/setup_nginx_cache_conf.sh first."
fi

DEST_FILE="$SITES_AVAILABLE_DIR/$DOMAIN"

# --- Diff ---
if [ -f "$DEST_FILE" ]; then
  if sudo diff -q "$DEST_FILE" "$TEMP_CONF" > /dev/null 2>&1; then
    log_success "$DEST_FILE is already up to date. Nothing to do."
    exit 0
  fi
  log_info "Changes against the installed configuration:"
  sudo diff -u "$DEST_FILE" "$TEMP_CONF" || true
else
  log_info "No existing $DEST_FILE. A new file will be created."
fi

if [ "$DRY_RUN" = "true" ]; then
  log_info "Dry run: nothing was written."
  exit 0
fi

# This replaces the installed file with a freshly rendered template. Any manual edit made directly
# in /etc/nginx/sites-available is overwritten; it is kept only in the backup taken below. Read the
# diff printed above before answering.
if [ "$ASSUME_YES" != "true" ]; then
  echo -n "Install this configuration to $DEST_FILE? [y/N]: "
  read -r ANSWER
  case "$ANSWER" in
    y|Y|yes|YES) ;;
    *)
      log_info "Aborted by the user. Nothing was written."
      exit 0
      ;;
  esac
fi

# --- Backup ---
BACKUP_FILE=""
if [ -f "$DEST_FILE" ]; then
  sudo mkdir -p "$BACKUP_DIR"
  BACKUP_FILE="$BACKUP_DIR/${DOMAIN}.$(date +%Y%m%d-%H%M%S)"
  sudo cp -p "$DEST_FILE" "$BACKUP_FILE"
  log_info "Backed up current configuration to $BACKUP_FILE"

  # Keep only the newest MAX_BACKUPS backups of this domain
  OLD_BACKUPS=$(sudo ls -1t "$BACKUP_DIR" 2>/dev/null | grep "^${DOMAIN}\." | tail -n +$((MAX_BACKUPS + 1)) || true)
  if [ -n "$OLD_BACKUPS" ]; then
    while IFS= read -r old; do
      [ -n "$old" ] && sudo rm -f "$BACKUP_DIR/$old"
    done <<< "$OLD_BACKUPS"
  fi
fi

# --- Install ---
sudo mkdir -p "$SITES_AVAILABLE_DIR"
sudo cp "$TEMP_CONF" "$DEST_FILE"
sudo chown root:root "$DEST_FILE"
sudo chmod 644 "$DEST_FILE"
log_success "Installed $DEST_FILE"

LINK_CREATED="false"
if [ ! -e "$SITES_ENABLED_DIR/$DOMAIN" ]; then
  sudo ln -s "$DEST_FILE" "$SITES_ENABLED_DIR/$DOMAIN"
  LINK_CREATED="true"
  log_success "Enabled site: $SITES_ENABLED_DIR/$DOMAIN"
fi

# --- Validate, and roll back when the new configuration is rejected ---
if ! sudo nginx -t; then
  log_error "nginx -t failed. Rolling back."
  if [ -n "$BACKUP_FILE" ]; then
    sudo cp -p "$BACKUP_FILE" "$DEST_FILE"
    log_info "Restored the previous configuration from $BACKUP_FILE"
  else
    sudo rm -f "$DEST_FILE"
    log_info "Removed $DEST_FILE (it did not exist before this run)."
  fi
  if [ "$LINK_CREATED" = "true" ]; then
    sudo rm -f "$SITES_ENABLED_DIR/$DOMAIN"
    log_info "Removed $SITES_ENABLED_DIR/$DOMAIN"
  fi
  exit 1
fi

log_success "nginx configuration test passed."

if [ "$RELOAD" = "true" ]; then
  sudo systemctl reload nginx
  log_success "Nginx reloaded."
else
  log_info "Skipped reload. Apply it with: sudo systemctl reload nginx"
fi

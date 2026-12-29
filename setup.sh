#!/usr/bin/env bash
set -e
# Category: Config
# Description: Main setup script for Odoo deployment (Docker, Env, Secrets, etc.)
# Usage: ./setup.sh
# Dependencies: docker, git, sudo, openssl, awk, grep

# Detect Repository Owner to run non-root commands as that user
CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$(dirname "$(readlink -f "$0")")" rev-parse --show-toplevel)
SERVICE_NAME=$(basename "$PATH_TO_ODOO")
# cron ignores /etc/cron.d files whose name has any character outside
# [A-Za-z0-9_-] (e.g. a '.' in the service name), so cron file names use this.
CRON_SERVICE_NAME="${SERVICE_NAME//[^A-Za-z0-9_-]/_}"
REPOSITORY_OWNER=$(stat -c '%U' "$PATH_TO_ODOO")

# Compatibility Alias
REPOSITORY_DIRPATH="$PATH_TO_ODOO"

# Configuration
ENV_FILE="$PATH_TO_ODOO/.env"
UPDATE_SCRIPT="$PATH_TO_ODOO/scripts/update-env-file.sh"
MAX_BACKUPS=3

ODOO_LINUX_USER="odoo"
DEVOPS_USER="devops"

# Define the paths
DB_USER_SECRET="$PATH_TO_ODOO/.secrets/db_user"
DB_PASSWORD_SECRET="$PATH_TO_ODOO/.secrets/db_password"
DOCKER_COMPOSE_FILE="$PATH_TO_ODOO/docker-compose.yml"
# ENV_FILE is already defined above
GIT_DIR="$PATH_TO_ODOO/git"
ODOO_BASE_DIR="$PATH_TO_ODOO/odoo-base"
ODOO_CONF_FILE="$PATH_TO_ODOO/conf/odoo.conf"
ODOO_DATADIR="/var/lib/odoo"
ODOO_DATADIR_SERVICE="$ODOO_DATADIR/$SERVICE_NAME"
ODOO_LOG_DIR="/var/log/odoo"
ODOO_LOG_DIR_SERVICE="$ODOO_LOG_DIR/$SERVICE_NAME"
REQUIREMENTS_FILE="$PATH_TO_ODOO/requirements.txt"

# Source OS detection library (sets OS_FAMILY and PKG_MANAGER)
# shellcheck source=scripts/lib/os_detect.sh
source "$CURRENT_DIR/scripts/lib/os_detect.sh"

# --- Logging Functions & Colors ---
# Define colors for log messages
readonly COLOR_RESET="\033[0m"
readonly COLOR_INFO="\033[0;34m"
readonly COLOR_SUCCESS="\033[0;32m"
readonly COLOR_WARN="\033[1;33m"
readonly COLOR_ERROR="\033[0;31m"

# Function to log messages with a specific color and emoji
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
  log_error "Note: The specific error message should be printed in the lines above this error."
  exit "$exit_code"
}

trap 'error_handler $? $LINENO "$BASH_COMMAND"' ERR
# ------------------------------------

# Global Variable
TODO=()
IS_NON_INTERACTIVE=false

function checkAddonsPathOnOdooConfFile() {
  addons_string="$(grep 'addons_path' $ODOO_CONF_FILE | grep -v '#' | grep -o 'addons_path = \([^)]*\)' | sed 's/addons_path = //')"

  log_info "You have defined this addons_path on $ODOO_CONF_FILE: $addons_string"

  # shellcheck disable=SC2206
  addons_array=(${addons_string//,/ }) # Intentionally splitting string into array

  for addons_path in "${addons_array[@]}"; do

    if ! echo "$addons_path" | grep -q "/opt/odoo/"; then
      log_error "The addons_path ($addons_path) should be started with /opt/odoo/."
      TODO+=("Please check your odoo.conf file. The addons_path ($addons_path) should be started with /opt/odoo.")
    else
      addons_path_onhost="${addons_path/\/opt\/odoo/$REPOSITORY_DIRPATH}"

      if [ ! -d "$addons_path_onhost" ]; then
        log_error "$addons_path on your conf file is not valid."
        TODO+=("Please check this directory: $addons_path_onhost. Make sure it exists and contains your odoo addons. The addons_path defined in your $ODOO_CONF_FILE: $addons_path.")
      else
        log_success "This addons_path is valid: $addons_path"
      fi
    fi
  done
}

function checkImportantEnvVariable() {
  local param=$1
  local env_file=$2

  env_variable_value=$(grep "^$param=" "$env_file" | cut -d '=' -f 2)

  if [ "$env_variable_value" == "" ]; then
    log_error "$param variable has empty value."
    TODO+=("Please fill in the $param variable in your $env_file file.")
  else
    log_success "$param is set to $env_variable_value"
  fi
}

function createDataDir() {
  ACTIVE_DEP=$(grep "^ACTIVE_DEPLOYMENT=" "$ENV_FILE" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g; s/[[:space:]\n]*$//g' || true)
  if [ -n "$ACTIVE_DEP" ]; then
    ODOO_DATADIR_SERVICE="$ODOO_DATADIR/${SERVICE_NAME}-${ACTIVE_DEP}"
  else
    ODOO_DATADIR_SERVICE="$ODOO_DATADIR/$SERVICE_NAME"
  fi

  log_info "Create Odoo datadir... (path: $ODOO_DATADIR_SERVICE)"

  # Shared by every deployment on the VPS: use -p, since parallel setups can
  # both pass the -d check and the second plain mkdir fails with "File exists".
  if [ ! -d "$ODOO_DATADIR" ]; then
    sudo mkdir -p "$ODOO_DATADIR"
    sudo chown "$ODOO_LINUX_USER":"$ODOO_LINUX_USER" $ODOO_DATADIR
  fi

  if [ ! -d "$ODOO_DATADIR_SERVICE" ]; then
    sudo mkdir "$ODOO_DATADIR_SERVICE"
    sudo chown "$ODOO_LINUX_USER":"$ODOO_LINUX_USER" "$ODOO_DATADIR_SERVICE"
  fi

  if [ ! -d "$ODOO_DATADIR_SERVICE/filestore" ]; then
    sudo mkdir "$ODOO_DATADIR_SERVICE/filestore"
    sudo chown "$ODOO_LINUX_USER":"$ODOO_LINUX_USER" "$ODOO_DATADIR_SERVICE/filestore"
  fi

  writeDatadirVariableOnEnvFile
}

function createLogDir() {
  ACTIVE_DEP=$(grep "^ACTIVE_DEPLOYMENT=" "$ENV_FILE" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g; s/[[:space:]\n]*$//g' || true)
  if [ -n "$ACTIVE_DEP" ]; then
    ODOO_LOG_DIR_SERVICE="$ODOO_LOG_DIR/${SERVICE_NAME}-${ACTIVE_DEP}"
  else
    ODOO_LOG_DIR_SERVICE="$ODOO_LOG_DIR/$SERVICE_NAME"
  fi

  log_info "Create log directory... (path: $ODOO_LOG_DIR_SERVICE)"

  # Shared by every deployment on the VPS: use -p, since parallel setups can
  # both pass the -d check and the second plain mkdir fails with "File exists".
  if [ ! -d "$ODOO_LOG_DIR" ]; then
    sudo mkdir -p "$ODOO_LOG_DIR"
    sudo chown "$ODOO_LINUX_USER":"$ODOO_LINUX_USER" $ODOO_LOG_DIR
  fi

  if [ ! -d "$ODOO_LOG_DIR_SERVICE" ]; then
    sudo mkdir "$ODOO_LOG_DIR_SERVICE"
    sudo chown "$ODOO_LINUX_USER":"$ODOO_LINUX_USER" "$ODOO_LOG_DIR_SERVICE"
  fi

  if [ ! -d "$ODOO_LOG_DIR/_utilities" ]; then
    sudo mkdir -p "$ODOO_LOG_DIR/_utilities"
  fi

  writeLogDirVariableOnEnvFile
  installOdooLogRotator
}

function createOdooUtilitiesFromEntrypoint() {
  param=$1

  log_info "Create odoo shell command from entrypoint.sh..."

  entrypoint_file="$REPOSITORY_DIRPATH/entrypoint.sh"
  odoo_utility_file="$REPOSITORY_DIRPATH/utilities/odoo-$param"

  cp "$entrypoint_file" "$odoo_utility_file"

  # shellcheck disable=SC2016
  sed -i 's/: "${PORT:=8069}"/PORT="$(get_free_port 55000 60000)"/' "$odoo_utility_file"
  # shellcheck disable=SC2016
  sed -i 's/: "${GEVENT_PORT:=8072}"/GEVENT_PORT="$(get_free_port 50000 54999)"/' "$odoo_utility_file"
  # Never block CLI utilities on debugpy (--wait-for-client) when DEBUG=Y in .env
  sed -i 's/\[ "\$DEBUG" == "Y" \]/[ "N" == "Y" ]/' "$odoo_utility_file"

  # Use a temporary file and a "Here Document" to avoid complex sed escaping
  temp_header_file=$(mktemp)

  # The 'EOF' is quoted to prevent any variable expansion within the block.
  # This is crucial because variables like $1 need to be interpreted by the
  # generated script, not by this setup script.
  if [[ "$param" == "shell" ]]; then
    cat <<'EOF' > "$temp_header_file"
DATABASE_NAME_OR_HELP=$1
UPDATE_MODULES=$2

function show_help() {
  echo "Usage: odoo-shell [database_name|help]"
  echo "Parameters:"
  echo "  database_name: The name of the database you want to start the Odoo shell with"
  echo ""
  echo "  help:"
  echo "    help, -h, --help: Show this help message and exit"
}
EOF
  elif [[ "$param" == "module-upgrade" ]]; then
    cat <<'EOF' > "$temp_header_file"
DATABASE_NAME_OR_HELP=$1
UPDATE_MODULES=$2

function show_help() {
  echo "Usage: odoo-module-upgrade [database_name|help] --update=module1,module2,..."
  echo "Parameters:"
  echo "  database_name: The name of the database where the modules will be upgraded"
  echo "  --update: Comma-separated list of modules to upgrade (REQUIRED)"
  echo ""
  echo "  help:"
  echo "    help, -h, --help: Show this help message and exit"
}
EOF
  elif [[ "$param" == "registry-reload" ]]; then
    cat <<'EOF' > "$temp_header_file"
DATABASE_NAME_OR_HELP=$1
UPDATE_MODULES=$2

function show_help() {
  echo "Usage: odoo-registry-reload [database_name|help]"
  echo "Parameters:"
  echo "  database_name: The name of the database to reload the Odoo registry for"
  echo ""
  echo "  help:"
  echo "    help, -h, --help: Show this help message and exit"
}
EOF
  fi

  cat <<'EOF' >> "$temp_header_file"

case "$DATABASE_NAME_OR_HELP" in
  help|-h|--help) show_help; exit 1 ;;
  "") show_help; exit 1 ;;
  *) DB_NAME=$DATABASE_NAME_OR_HELP ;;
esac

function get_free_port() {
  local start=$1
  local end=$2
  local port
  # Try 200 distinct random ports from the range
  for port in $(shuf -i "$start-$end" -n 200); do
    # Check TCP port availability using python (since it is installed)
    if python3 -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_STREAM); s.bind(('', $port))" 2>/dev/null; then
       echo "$port"
       return 0
    fi
  done
  echo "Could not find a free port in range $start-$end after 200 attempts" >&2
  return 1
}
EOF

  # Replace the PARAM placeholder with the actual script name (e.g., "shell")
  sed -i "s/PARAM/$param/g" "$temp_header_file"
  # Inject the content of the temp file after line 1 of the utility script
  sed -i '1r '"$temp_header_file" "$odoo_utility_file"
  # Clean up the temporary file
  rm "$temp_header_file"

  if [[ "$param" == "shell" ]]; then

    # shellcheck disable=SC2016
    sed -i 's|"/opt/odoo/odoo-base/$ODOO_BASE_DIRECTORY/odoo-bin"|"/opt/odoo/odoo-base/$ODOO_BASE_DIRECTORY/odoo-bin\" shell|' "$odoo_utility_file"

  elif [[ "$param" == "module-upgrade" ]]; then
    # Use a temporary file for the module upgrade logic to keep it readable
    temp_upgrade_logic=$(mktemp)
    cat <<'EOF' > "$temp_upgrade_logic"

if [[ "$UPDATE_MODULES" != "--update="* ]]; then
  echo "[$$(date +'%Y-%m-%d %H:%M:%S')] 🔴 ERROR?! This script needs the --update parameter."
  echo "Usage: odoo-PARAM [database_name|help] --update=module1,module2,..."
  exit 1;
fi
UPDATE_MODULES="${UPDATE_MODULES#--update=}"
add_arg "update" "$UPDATE_MODULES"
add_arg "stop-after-init"
EOF
    sed -i "s/PARAM/$param/g" "$temp_upgrade_logic"
    # Use sed 'r' to read the temp file and insert it after the matching line
    # shellcheck disable=SC2016
    sed -i '/ODOO_BASE_DIRECTORY=\$(basename "\$ODOO_BASE_DIRECTORY")/r '"$temp_upgrade_logic" "$odoo_utility_file"
    rm "$temp_upgrade_logic"
  elif [[ "$param" == "registry-reload" ]]; then
    # shellcheck disable=SC2016
    sed -i 's|"/opt/odoo/odoo-base/$ODOO_BASE_DIRECTORY/odoo-bin"|"/opt/odoo/odoo-base/$ODOO_BASE_DIRECTORY/odoo-bin\" shell|' "$odoo_utility_file"
    sed -i "s|exec python|echo \"import odoo.modules.registry; odoo.modules.registry.Registry.new(odoo.tools.config['db_name'])\" \| exec python|" "$odoo_utility_file"
  fi

  # delete line on pattern
  # shellcheck disable=SC2016
  sed -i '/ODOO_LOG_FILE=$ODOO_LOG_DIR_SERVICE\/$SERVICE_NAME.log/d' "$odoo_utility_file"
  # shellcheck disable=SC2016
  sed -i '/add_arg "logfile" "$ODOO_LOG_FILE"/d' "$odoo_utility_file"

  # Remove the bypass command check as it conflicts with script arguments
  sed -i '/# Check for bypass commands/,/esac/d' "$odoo_utility_file"

  chown "$REPOSITORY_OWNER":"$REPOSITORY_OWNER" "$odoo_utility_file"
}

function generateDockerComposeAndDockerfile() {
  log_info "Create docker-compose.yml file..."

  cp "$PATH_TO_ODOO/docker-compose.yml.example" "$PATH_TO_ODOO/docker-compose.yml"
  chown "$REPOSITORY_OWNER":"$REPOSITORY_OWNER" "$PATH_TO_ODOO/docker-compose.yml"

  # Configure Docker Network Mode
  DOCKER_NETWORK_MODE=$(grep "^DOCKER_NETWORK_MODE=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  if [ -z "$DOCKER_NETWORK_MODE" ] || [ "$DOCKER_NETWORK_MODE" = "host" ]; then
    log_info "Configuring docker-compose for 'host' network mode..."
    sed -i 's/# <<NETWORK_MODE_PLACEHOLDER>>/network_mode: "host"/' "$DOCKER_COMPOSE_FILE"
    sed -i '/# <<NETWORKS_PLACEHOLDER>>/d' "$DOCKER_COMPOSE_FILE"
    sed -i '/# <<TOP_LEVEL_NETWORKS_PLACEHOLDER>>/d' "$DOCKER_COMPOSE_FILE"
  else
    log_info "Configuring docker-compose for external network(s): $DOCKER_NETWORK_MODE"
    # Uncomment ports since we are not in host mode
    sed -i -E 's/^([ \t]*)#ports:/\1ports:/' "$DOCKER_COMPOSE_FILE"
    sed -i -E 's/^([ \t]*)#  - "\$\{PORT\}:/\1  - "${PORT}:/' "$DOCKER_COMPOSE_FILE"
    sed -i -E 's/^([ \t]*)#  - "\$\{GEVENT_PORT\}:/\1  - "${GEVENT_PORT}:/' "$DOCKER_COMPOSE_FILE"

    # Remove network_mode placeholder
    sed -i '/# <<NETWORK_MODE_PLACEHOLDER>>/d' "$DOCKER_COMPOSE_FILE"

    # Inject service networks block
    sed -i 's/# <<NETWORKS_PLACEHOLDER>>/networks:/' "$DOCKER_COMPOSE_FILE"
    IFS=',' read -ra NET_ADDR <<< "$DOCKER_NETWORK_MODE"
    for net in "${NET_ADDR[@]}"; do
      # Avoid leading spaces in variable expansion
      net=$(echo "$net" | xargs)
      sed -i "/networks:/a \      - ${net}" "$DOCKER_COMPOSE_FILE"
    done

    # Inject top-level networks block
    sed -i 's/# <<TOP_LEVEL_NETWORKS_PLACEHOLDER>>/networks:/' "$DOCKER_COMPOSE_FILE"
    for net in "${NET_ADDR[@]}"; do
      net=$(echo "$net" | xargs)
      cat <<EOF >> "$DOCKER_COMPOSE_FILE"
  ${net}:
    external: true
EOF
    done
  fi

  # Configure Traefik Labels
  REVERSE_PROXY_TYPE=$(grep "^REVERSE_PROXY_TYPE=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  TRAEFIK_DOMAIN=$(grep "^TRAEFIK_DOMAIN=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  TRAEFIK_CERTRESOLVER=$(grep "^TRAEFIK_CERTRESOLVER=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  [ -z "$TRAEFIK_CERTRESOLVER" ] && TRAEFIK_CERTRESOLVER="myresolver"
  TRAEFIK_NETWORK=$(grep "^TRAEFIK_NETWORK=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  [ -z "$TRAEFIK_NETWORK" ] && TRAEFIK_NETWORK="proxy"
  ODOO_VERSION=$(grep "^ODOO_VERSION=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')

  if [[ "$REVERSE_PROXY_TYPE" == "traefik" ]]; then
    log_info "Configuring docker-compose for Traefik reverse proxy..."
    if [[ -z "$TRAEFIK_DOMAIN" ]]; then
      log_error "TRAEFIK_DOMAIN is empty in .env but REVERSE_PROXY_TYPE is set to traefik."
      log_error "Please define TRAEFIK_DOMAIN in your .env file to continue."
      exit 1
    fi

    local ws_path="/longpolling"
    # Check if ODOO_VERSION is 16.0 or higher, or latest
    if [[ "$ODOO_VERSION" == "16.0" || "$ODOO_VERSION" == "17.0" || "$ODOO_VERSION" == "18.0" || "$ODOO_VERSION" == "latest" ]] || [[ "$ODOO_VERSION" > "16" ]]; then
      ws_path="/websocket"
    fi
    log_info "Detected Odoo Version $ODOO_VERSION. Using $ws_path for Traefik WS routing."

    local TARGET_PORT
    TARGET_PORT=$(grep "^PORT=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    local TARGET_GEVENT_PORT
    TARGET_GEVENT_PORT=$(grep "^GEVENT_PORT=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    [ -z "$TARGET_PORT" ] && TARGET_PORT="8069"
    [ -z "$TARGET_GEVENT_PORT" ] && TARGET_GEVENT_PORT="8072"

    local traefik_labels="    labels:\n"
    traefik_labels+="      - 'traefik.enable=true'\n"
    traefik_labels+="      - 'traefik.docker.network=${TRAEFIK_NETWORK}'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-${SERVICE_NAME}.rule=Host(\"${TRAEFIK_DOMAIN}\")'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-${SERVICE_NAME}.entrypoints=websecure'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-${SERVICE_NAME}.tls.certresolver=${TRAEFIK_CERTRESOLVER}'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-${SERVICE_NAME}.service=odoo-service-${SERVICE_NAME}'\n"
    traefik_labels+="      - 'traefik.http.services.odoo-service-${SERVICE_NAME}.loadbalancer.server.port=${TARGET_PORT}'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-ws-${SERVICE_NAME}.rule=Host(\"${TRAEFIK_DOMAIN}\") \&\& PathPrefix(\"${ws_path}\")'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-ws-${SERVICE_NAME}.entrypoints=websecure'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-ws-${SERVICE_NAME}.tls=true'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-ws-${SERVICE_NAME}.service=odoo-ws-service-${SERVICE_NAME}'\n"
    traefik_labels+="      - 'traefik.http.services.odoo-ws-service-${SERVICE_NAME}.loadbalancer.server.port=${TARGET_GEVENT_PORT}'\n"
    # queue_job: /queue_job/runjob runs a job as superuser without login for anyone who knows its UUID. The job
    # runner calls Odoo inside the container, never through Traefik, so these requests are turned into a 404
    # (the path is replaced before Odoo sees it). The module's static files (its app icon) stay reachable.
    # Paths starting with "//" are closed too: Traefik matches them as they are, but Odoo reads "//queue_job/..."
    # as "/queue_job/...", and nothing in Odoo uses such a path. ("\&" and "\|" keep the sed below literal.)
    traefik_labels+="      - 'traefik.http.routers.odoo-qj-${SERVICE_NAME}.rule=Host(\"${TRAEFIK_DOMAIN}\") \&\& ((PathPrefix(\"/queue_job/\") \&\& !PathPrefix(\"/queue_job/static/\")) \|\| PathPrefix(\"//\"))'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-qj-${SERVICE_NAME}.priority=1000'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-qj-${SERVICE_NAME}.entrypoints=websecure'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-qj-${SERVICE_NAME}.tls=true'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-qj-${SERVICE_NAME}.middlewares=odoo-qj-block-${SERVICE_NAME}'\n"
    traefik_labels+="      - 'traefik.http.routers.odoo-qj-${SERVICE_NAME}.service=odoo-service-${SERVICE_NAME}'\n"
    traefik_labels+="      - 'traefik.http.middlewares.odoo-qj-block-${SERVICE_NAME}.replacepath.path=/queue_job_blocked'"

    sed -i "s|.*# <<TRAEFIK_LABELS_PLACEHOLDER>>.*|${traefik_labels}|" "$DOCKER_COMPOSE_FILE"
  else
    sed -i '/# <<TRAEFIK_LABELS_PLACEHOLDER>>/d' "$DOCKER_COMPOSE_FILE"
  fi

  # Inject Custom Secrets from .env
  custom_secrets=$(grep "^CUSTOM_SECRETS_FILES=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  if [ -n "$custom_secrets" ]; then
    log_info "Found custom secrets: $custom_secrets. Injecting into docker-compose.yml..."
    IFS=',' read -ra ADDR <<< "$custom_secrets"
    for secret in "${ADDR[@]}"; do
      # trim whitespace
      secret=$(echo "$secret" | xargs)
      if [ -n "$secret" ]; then
        if [ -f "$PATH_TO_ODOO/.secrets/$secret" ]; then
          setPermissionFileToReadOnlyAndOnlyTo "$ODOO_LINUX_USER" "$PATH_TO_ODOO/.secrets/$secret"

          # Inject into services > odoo > secrets
          sed -i "/      - db_password/a \      - $secret" "$DOCKER_COMPOSE_FILE"

          # Inject into top-level secrets
          cat <<EOF >> "$DOCKER_COMPOSE_FILE"
  $secret:
    file: .secrets/$secret
EOF
        else
          log_error "Secret file '.secrets/$secret' does not exist."
          TODO+=("Please create '.secrets/$secret' file or remove it from CUSTOM_SECRETS_FILES in .env.")
        fi
      fi
    done
  fi

  generateDockerFile
}

function generateDockerFile() {
  # _inherit = generateDockerComposeFile

  log_info "Create $PATH_TO_ODOO/dockerfile..."
  cp "$PATH_TO_ODOO/dockerfile.example" "$PATH_TO_ODOO/dockerfile"
  chown "$REPOSITORY_OWNER":"$REPOSITORY_OWNER" "$PATH_TO_ODOO/dockerfile"

  log_info "Setting up $PATH_TO_ODOO/dockerfile with mount strategy..."

  FAKETIME=$(grep "^FAKETIME=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  if [ -n "$FAKETIME" ]; then
    validateDatetimeFormat "$FAKETIME" " FAKETIME on .env file" || true
  fi
}

function run_psql_setup() {
  local env_file="$REPOSITORY_DIRPATH/.env"
  local db_host=$(grep "^DB_HOST=" "$env_file" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g' || true)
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
    local db_port=$(grep "^DB_PORT=" "$env_file" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g' || true)
    local db_user=$(cat "$REPOSITORY_DIRPATH/.secrets/db_user" 2>/dev/null || true)
    local db_pass=$(cat "$REPOSITORY_DIRPATH/.secrets/db_password" 2>/dev/null || true)
    local docker_net=$(grep "^DOCKER_NETWORK_MODE=" "$env_file" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g' || true)
    [ -z "$db_port" ] && db_port="5432"
    [ -z "$docker_net" ] && docker_net="host"
    local net=$(echo "$docker_net" | cut -d "," -f 1)
    PGPASSWORD="$db_pass" docker run -i --rm --network="$net" -e PGPASSWORD postgres psql -h "$db_host" -p "$db_port" -U "$db_user" "${db_default[@]}" "$@"
  else
    sudo -u postgres psql "${db_default[@]}" "$@"
  fi
}

function generatePostgresPassword() {
  # _inherit = generatePostgresSecrets

  postgresusername=$1

  log_info "Regenerate Postgres password..."

  POSTGRES_ODOO_PASSWORD=$(openssl rand -base64 64 | tr -d '\n')

  run_psql_setup -c "ALTER ROLE \"$postgresusername\" WITH PASSWORD '$POSTGRES_ODOO_PASSWORD';" > /dev/null 2>&1

  writeTextFile "$POSTGRES_ODOO_PASSWORD" "$DB_PASSWORD_SECRET" "password"
}

function generatePostgresSecrets() {
  DEPLOYMENT_NAME=$(grep "^ACTIVE_DEPLOYMENT=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g' || true)
  [ -z "$DEPLOYMENT_NAME" ] && DEPLOYMENT_NAME=$(grep "^DEPLOYMENT_NAME=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g' || true)

  if [ -n "$DEPLOYMENT_NAME" ]; then
    POSTGRES_ODOO_USERNAME="${SERVICE_NAME}_${DEPLOYMENT_NAME}"
  else
    POSTGRES_ODOO_USERNAME="$SERVICE_NAME"
  fi

  DB_HOST=$(grep "^DB_HOST=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')

  if [ -n "$DB_HOST" ] && [ "$DB_HOST" != "localhost" ]; then
    log_info "DB_HOST is set to '$DB_HOST'. Skipping automatic PostgreSQL user creation."

    POSTGRES_ODOO_PASSWORD=$(openssl rand -base64 64 | tr -d '\n')
    writeTextFile "$POSTGRES_ODOO_USERNAME" "$DB_USER_SECRET" "username"
    writeTextFile "$POSTGRES_ODOO_PASSWORD" "$DB_PASSWORD_SECRET" "password"
    setPermissionFileToReadOnlyAndOnlyTo "$ODOO_LINUX_USER" "$DB_USER_SECRET"
    setPermissionFileToReadOnlyAndOnlyTo "$ODOO_LINUX_USER" "$DB_PASSWORD_SECRET"

    TODO+=(
"${COLOR_WARN}===================================================================${COLOR_RESET}
${COLOR_WARN}MANUAL DATABASE SETUP REQUIRED${COLOR_RESET}
You are connecting to a remote/containerized PostgreSQL database ($DB_HOST).
The local .secrets files have been generated, but the database role was not automatically created.
Please copy and paste the following credentials into your docker-postgresql create user script:

  ${COLOR_SUCCESS}DB USERNAME:${COLOR_RESET} $POSTGRES_ODOO_USERNAME
  ${COLOR_SUCCESS}DB PASSWORD:${COLOR_RESET} $POSTGRES_ODOO_PASSWORD

You can enter the following command to create the user and password:
  - ${COLOR_INFO} docker compose exec enter_your_postgres_service_name psql -U postgres -c \"CREATE ROLE \\\"$POSTGRES_ODOO_USERNAME\\\" LOGIN CREATEDB PASSWORD '$POSTGRES_ODOO_PASSWORD';\"${COLOR_RESET}
  - ${COLOR_INFO} sudo -u postgres psql -c \"CREATE ROLE \\\"$POSTGRES_ODOO_USERNAME\\\" LOGIN CREATEDB PASSWORD '$POSTGRES_ODOO_PASSWORD';\"${COLOR_RESET}


${COLOR_WARN}===================================================================${COLOR_RESET}"
    )
    return
  fi

  if sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$POSTGRES_ODOO_USERNAME'" 2>/dev/null | grep -q 1; then
    log_success "User $POSTGRES_ODOO_USERNAME already exists."
  else
    log_info "User $POSTGRES_ODOO_USERNAME doesn't exist. Creating the user..."
    sudo -u postgres psql -c "CREATE ROLE \"$POSTGRES_ODOO_USERNAME\" LOGIN CREATEDB;" > /dev/null 2>&1
  fi

  writeTextFile "$POSTGRES_ODOO_USERNAME" "$DB_USER_SECRET" "username"

  generatePostgresPassword "$POSTGRES_ODOO_USERNAME"

  setPermissionFileToReadOnlyAndOnlyTo "$ODOO_LINUX_USER" "$DB_USER_SECRET"
  setPermissionFileToReadOnlyAndOnlyTo "$ODOO_LINUX_USER" "$DB_PASSWORD_SECRET"
}


function getSubDirectories() {
  # _inherit = writeGitHash

  dir=$1
  subdirs="$(ls -d "$dir"/*/)"
  echo "$subdirs"
}

function installDockerServiceRestartorScript() {
  log_info "Install Docker service restartor script and cron job..."

  # create a script that restarts the docker service
  cat <<-EOF > "/usr/local/sbin/restart_$SERVICE_NAME"
#!/bin/bash

exec > >(tee -a /var/log/odoo/_utilities/restart_$SERVICE_NAME.log) 2>&1

docker compose -f $REPOSITORY_DIRPATH/$DOCKER_COMPOSE_FILE restart
EOF

  chmod +x "/usr/local/sbin/restart_$SERVICE_NAME"

  # install cronjob
  # Older installs wrote the raw service name, which cron never ran if it had a dot.
  if [ "$CRON_SERVICE_NAME" != "$SERVICE_NAME" ]; then
    rm -f "/etc/cron.d/restart_$SERVICE_NAME"
  fi
  cat <<-EOF > "/etc/cron.d/restart_$CRON_SERVICE_NAME"
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

5 3 * * * root "/usr/local/sbin/restart_$SERVICE_NAME"
EOF

  chmod 644 "/etc/cron.d/restart_$CRON_SERVICE_NAME"

  #install logrotation for restart_$SERVICE_NAME.log
  cat <<-EOF > "/etc/logrotate.d/restart_$SERVICE_NAME"
/var/log/odoo/_utilities/restart_$SERVICE_NAME.log {
  rotate 14
  olddir /var/log/odoo/_utilities/restart_$SERVICE_NAME.log-old
  su root root
  daily
  missingok
  #notifempty
  nocreate
  createolddir 755 root root
  renamecopy
  compress
  compresscmd /usr/bin/xz
  compressoptions -ze -T 4
  delaycompress
  dateext
  dateformat -%Y%m%d-%H%M%S
}
EOF
}

function installOdooLogRotator() {
  # _inherit = createLogDir
  local active_svc="$SERVICE_NAME"
  ACTIVE_DEP=$(grep "^ACTIVE_DEPLOYMENT=" "$ENV_FILE" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g; s/[[:space:]\n]*$//g' || true)
  [ -n "$ACTIVE_DEP" ] && active_svc="${SERVICE_NAME}-${ACTIVE_DEP}"

  log_filename="$ODOO_LOG_DIR_SERVICE/$active_svc.log"

  cat <<-EOF > ~/"$active_svc"
$log_filename {
    rotate 14
    olddir $log_filename-old
    su $ODOO_LINUX_USER $ODOO_LINUX_USER
    daily
    missingok
    #notifempty
    nocreate
    createolddir 755 $ODOO_LINUX_USER $ODOO_LINUX_USER
    renamecopy
    compress
    compresscmd /usr/bin/xz
    compressoptions -ze -T 4
    delaycompress
    dateext
    dateformat -%Y%m%d-%H%M%S
}
EOF

  sudo chown root:root ~/"$active_svc"
  sudo chmod 644 ~/"$active_svc"

  sudo mv ~/"$active_svc" "/etc/logrotate.d/$active_svc"
}

function installPostgresRestartorScript() {
  log_info "Install Postgresql restartor script and cron job..."
  # create a script that restarts the postgresql service
  cat <<-EOF > /usr/local/sbin/restart_postgres
#!/bin/bash

exec > >(tee -a /var/log/odoo/_utilities/restart_postgres.log) 2>&1

echo "[$(date +"%Y-%m-%d %H:%M:%S")] 🟦 Restarting Postgresql service..."
sudo systemctl restart postgresql

EOF

  chmod +x /usr/local/sbin/restart_postgres

  # install cronjob
  cat <<-EOF > /etc/cron.d/restart_postgres
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

0 3 * * * root /usr/local/sbin/restart_postgres
EOF

  chmod 644 /etc/cron.d/restart_postgres

  #install logrotation for restart_postgres.log
  cat <<-EOF > /etc/logrotate.d/restart_postgres
/var/log/odoo/_utilities/restart_postgres.log {
    rotate 14
    olddir /var/log/odoo/_utilities/restart_postgres.log-old
    su root root
    daily
    missingok
    #notifempty
    nocreate
    createolddir 755 root root
    renamecopy
    compress
    compresscmd /usr/bin/xz
    compressoptions -ze -T 4
    delaycompress
    dateext
    dateformat -%Y%m%d-%H%M%S
}
EOF
}

function selectMode() {
    if [ "$IS_NON_INTERACTIVE" = true ]; then
      log_warn "Non-interactive environment detected. Defaulting to '1 Development'."
      echo "1 Development"
      return 0
    fi

    while true; do
      printf "Select the deployment mode:\n"
      printf "[1] Development (Build locally, bind-mounts)\n"
      printf "[2] Builder (Build, check versions, push to registry)\n"
      printf "[3] Production (Pull from registry)\n"
      read -rp "Enter the number 1 - 3: " user_choice

      case $user_choice in
        1)
          echo "1 Development"
          break
          ;;
        2)
          echo "2 Builder"
          break
          ;;
        3)
          echo "3 Production"
          break
          ;;
        *)
          echo -e "\nInvalid Option.\n" >&2
          ;;
      esac
    done
}

function isDirectoryGitRepository() {
  dir=$1

  if [ -d "$dir/.git" ]; then
    if git rev-parse --is-inside-work-tree &>/dev/null; then
      return 0
    else
      return 1
    fi
  else
    return 1
  fi
}

function isDockerInstalled() {
  if ! command -v docker &>/dev/null; then
    log_error "docker command not found."
    TODO+=("Please install docker engine by following this docs: https://docs.docker.com/engine/install/")
  else
    log_success "docker command found"
  fi
}

function isPostgresInstalled() {
  DB_HOST=$(grep "^DB_HOST=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  if [ -n "$DB_HOST" ] && [ "$DB_HOST" != "localhost" ]; then
    log_info "DB_HOST is set to '$DB_HOST'. Skipping local psql check."
    return 0
  fi

  if ! command -v psql &>/dev/null; then
    log_error "psql command not found."
    if [ "$OS_FAMILY" = "rhel" ]; then
      TODO+=("Please install postgresql by running the following command: 'sudo $PKG_MANAGER install postgresql-server'")
    else
      TODO+=("Please install postgresql by running the following command: 'sudo apt install postgresql'")
    fi
    return 1
  else
    log_success "psql command found"
    return 0
  fi
}

function isInteger() {
  # _inherit = validateDatetimeFormat
  [[ "$1" =~ ^[0-9]+$ ]]
}

function isLogRotateInstalled() {
  if ! command -v logrotate &>/dev/null; then
    log_error "logrotate command not found."
    if [ "$OS_FAMILY" = "rhel" ]; then
      TODO+=("Please install logrotate by running the following command: 'sudo $PKG_MANAGER install logrotate'")
    else
      TODO+=("Please install logrotate by running the following command: 'sudo apt install logrotate'")
    fi
  else
    log_success "logrotate command found"
  fi
}

function isJqInstalled() {
  if ! command -v jq &>/dev/null; then
    log_error "jq command not found."
    if [ "$OS_FAMILY" = "rhel" ]; then
      TODO+=("Please install jq by running the following command: 'sudo $PKG_MANAGER install jq'")
    else
      TODO+=("Please install jq by running the following command: 'sudo apt install jq'")
    fi
  else
    log_success "jq command found"
  fi
}

function isSubDirectoryExists() {
  dir=$1
  todo=$2
  additional_info=$3
  only_one=$4

  if ls -d "$dir"/*/ >/dev/null 2>&1; then
    if [ -n "$only_one" ]; then
      if [ "$(find "$dir" -mindepth 1 -maxdepth 1 -type d | wc -l)" -ne 1 ]; then
        log_error "There are more than one directories found inside $dir. Please keep only one directory."

        TODO+=("Please remove the unnecessary directories inside $dir. Only keep one directory that contains your Odoo base.")
        return 1
      else
        log_success "A directory exists inside $dir"
        return 0
      fi
    else
      log_success "Directories exists inside $dir"
      return 0
    fi
  else
    if [ -n "$todo" ]; then
      TODO+=("$todo")
    fi

    if [ -n "$additional_info" ]; then
      log_info "$additional_info"
    else
      log_error "No directory found inside $dir"
    fi

    return 1
  fi
}

function isFileExists() {
  file=$1
  todo=$2

  if [ -f "$file" ]; then
    log_success "$file file exists"
    return 0
  else
    TODO+=("$todo")

    log_error "$file file does not exist"
    return 1
  fi
}

function isUserExist() {
  user_name=$1
  user_id=$2

  if ! id "$user_name" &>/dev/null; then
    log_info "Create a new $user_name user."
    # Parallel setups on a fresh VPS race here: useradd fails with "already
    # exists" or "cannot lock /etc/passwd" when another run gets there first.
    # Treat a user created meanwhile as success, and retry while locked.
    local attempt
    for attempt in 1 2 3 4 5; do
      if sudo useradd -m -u "$user_id" -s /bin/bash "$user_name"; then
        log_success "$user_name user created."
        return 0
      fi
      if id "$user_name" &>/dev/null; then
        log_success "$user_name user was created by another setup running in parallel."
        return 0
      fi
      log_warn "Failed to create $user_name user (attempt $attempt/5). Retrying in 2 seconds..."
      sleep 2
    done
    log_error "Failed to create $user_name user."
    exit 1
  else
    if [ "$(id -u "$user_name")" -ne "$user_id" ]; then
      log_error "$user_name user already exists but the user id is not $user_id."
      TODO+=("Please change the $user_name user id to $user_id using the following command: 'sudo usermod -u $user_id $user_name '")
    else
      log_success "$user_name user already exists."
    fi
  fi
}

function printTodo() {
  if [[ ${#TODO[@]} -gt 0 ]]; then
    echo

    printTodoMessage "${#TODO[@]}"

    echo
    for i in "${TODO[@]}"; do
      echo -e "🟦  $i"
    done

    echo
    echo

    printTodoMessage "${#TODO[@]}"

    return 1
  else
    return 0
  fi
}

function printTodoMessage() {
  todo_count=$1

  if [ "$todo_count" -eq 1 ]; then
    log_error "There is 1 thing that needs to be done before you can create your docker image."
  else
    log_error "There are $todo_count things that need to be done before you can create your docker image."
  fi
}

function setPermissionFileToReadOnlyAndOnlyTo() {
  owner=$1
  file=$2

  if [ -e "$file" ]; then
    sudo chmod 400 "$file"
    sudo chown -R "$owner":"$owner" "$file"
  else
    log_warn "File '$file' does not exist. Skipping permission setup."
  fi
}

function setupAutoDevops() {
  isUserExist "$DEVOPS_USER" 7689

  # This file is shared by every deployment on the VPS, so parallel setups
  # (batch "Setup Me!") write it at the same time. Stage it inside
  # /etc/sudoers.d (same filesystem) so the final `mv -f` is an atomic
  # rename(2): a cross-filesystem mv from /tmp unlinks and recreates the
  # target and fails with "File exists" when another run wins the race.
  # sudo ignores includedir files whose name contains '.', so the staged
  # file is never loaded half-written.
  local target_file="/etc/sudoers.d/00-devops_permissions"
  local temp_file
  temp_file=$(sudo mktemp /etc/sudoers.d/.00-devops_permissions.XXXXXX)

  sudo tee "$temp_file" >/dev/null <<EOF
devops ALL=(devopsadmin) NOPASSWD: \\
  /usr/bin/git, \\
  /usr/bin/docker compose *, \\
  /usr/bin/docker container prune -f, \\
  /usr/bin/docker image prune -f, \\
  /usr/bin/docker system prune -f

devops ALL=(root) NOPASSWD: \\
  /usr/bin/sync, \\
  /usr/bin/tee /proc/sys/vm/drop_caches

EOF

  sudo chmod 440 "$temp_file"
  sudo chown root:root "$temp_file"

  if sudo cmp -s "$temp_file" "$target_file"; then
    sudo rm -f "$temp_file"
    log_success "Sudoers file $target_file is already up to date."
    return 0
  fi

  if ! sudo visudo -cf "$temp_file" >/dev/null; then
    sudo rm -f "$temp_file"
    log_error "Generated sudoers rules for $target_file failed visudo validation. Keeping the existing file."
    return 1
  fi

  sudo mv -f "$temp_file" "$target_file"
}

function checkValidatorGitAccess() {
  local target_label="$1" verify_cmd="$2"
  shift 2
  local git_out pubkey
  if ! git_out=$("$@" 2>&1); then
    printf '%s\n' "$git_out" >&2
    local err_line
    pubkey=$(grep '^ssh-ed25519 ' <<< "$git_out" | tail -n1 || true)
    err_line=$(grep -E "User '.*' not found|sudo: user '.*' not found" <<< "$git_out" | tail -n1 | sed -E 's/^\[[^]]*\] ❌ //' || true)
    if [ -n "$pubkey" ]; then
      TODO+=("Snapshot drills: git access failed for $target_label. Add this deploy key to your git platform and verify with $verify_cmd:\n    $pubkey")
    elif [ -n "$err_line" ]; then
      TODO+=("Snapshot drills: $err_line")
    else
      TODO+=("Snapshot drills: git access failed for $target_label. Add a passwordless deploy key / credentials and verify with $verify_cmd")
    fi
    return 1
  fi
  return 0
}

function setupValidatorDocker() {
  # Snapshot drills (scripts/validate-snapshot.sh) run on the Secondary VPS with rootless Docker for the
  # snapshot user. Checked with the snapshot key (no admin needed); set up through a sudo admin on request.
  local host="$1" user="$2" port="$3" key="$4" admin out rc
  local tool="$REPOSITORY_DIRPATH/scripts/setup-validator-docker.sh"
  [ -x "$tool" ] || return 0
  # setup.sh runs with set -e: keep the check's exit code instead of letting it end the setup
  rc=0
  out=$("$tool" --check -t "$host" -u "$user" -p "$port" -i "$key" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    log_success "Secondary VPS is ready for snapshot drills (rootless Docker for $user@$host)."
    checkValidatorGitAccess "$user@$host" "./scripts/setup-validator-docker.sh --check-git" \
      "$tool" --check-git --create-key -t "$host" -u "$user" -p "$port" -i "$key" || true
    return 0
  fi
  if [ "$rc" -ne 3 ]; then
    TODO+=("Could not check the Secondary VPS for snapshot drills. Run ./scripts/setup-validator-docker.sh --check to see why.")
    return 0
  fi
  log_warn "Snapshot drills on $host need rootless Docker for $user. Missing:"
  grep '^\[!\]' <<< "$out" | sed 's/^/    /' >&2 || true
  if [ "$IS_NON_INTERACTIVE" != true ]; then
    read -rp "❓ Sudo admin account on $host to set it up now (leave empty to skip): " admin || admin=""
    if [ -n "$admin" ]; then
      if "$tool" -a "$admin" -t "$host" -u "$user" -p "$port"; then
        return 0
      elif "$tool" --check -t "$host" -u "$user" -p "$port" -i "$key" >/dev/null 2>&1; then
        checkValidatorGitAccess "$user@$host" "./scripts/setup-validator-docker.sh --check-git" \
          "$tool" --check-git --create-key -t "$host" -u "$user" -p "$port" -i "$key" || true
        return 0
      fi
    fi
  fi
  TODO+=("Snapshot drills: set up rootless Docker for $user on $host with ./scripts/setup-validator-docker.sh -a <sudo-admin of $host>")
}

function validateDatetimeFormat() {
  local datetime_string="$1"
  local varmsg="$2"
  local regex="^([0-9]{4})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})$"

  # 1. Check overall format using regex
  if [[ ! "$datetime_string" =~ $regex ]]; then
    log_error "Error$varmsg: Format does not match YYYY-MM-DD HH:MM:SS."
    TODO+=("Error$varmsg: Format does not match YYYY-MM-DD HH:MM:SS.")
    return 1
  fi

  # Extract components using BASH_REMATCH array
  local year="${BASH_REMATCH[1]}"
  local month="${BASH_REMATCH[2]}"
  local day="${BASH_REMATCH[3]}"
  local hour="${BASH_REMATCH[4]}"
  local minute="${BASH_REMATCH[5]}"
  local second="${BASH_REMATCH[6]}"

  # 2. Validate numerical ranges and basic date logic

  # Year: Simple check for 4 digits (regex already handles this)
  # For more advanced checks, you might check against a reasonable range (e.g., 1900-2100)
  # if (( year < 1900 || year > 2100 )); then #
  #   echo "$(getDate) 🔴 Error$varmsg: Year ($year) is out of a reasonable range (e.g., 1900-2100)."
  # TODO+=("Error$varmsg: Year ($year) is out of a reasonable range (e.g., 1900-2100).")
  #   return 1
  # fi

  # Month (01-12)
  if ! isInteger "$month" || (( 10#$month < 1 || 10#$month > 12 )); then
    log_error "Error$varmsg: Month ($month) is invalid. Must be between 01 and 12."
    TODO+=("Error$varmsg: Month ($month) is invalid. Must be between 01 and 12.")
    return 1
  fi

  # Day (01-31, with consideration for month and leap year)
  if ! isInteger "$day" || (( 10#$day < 1 || 10#$day > 31 )); then
    log_error "Error$varmsg: Day ($day) is invalid. Must be between 01 and 31."
    TODO+=("Error$varmsg: Day ($day) is invalid. Must be between 01 and 31.")
    return 1
  fi

  # Basic day-of-month validation (more robust check below)
  case "$month" in
    02) # February
      if (( year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) )); then
        # Leap year
        if (( 10#$day > 29 )); then
          log_error "Error$varmsg: Day ($day) is invalid for February in a leap year ($year)."
          TODO+=("Error$varmsg: Day ($day) is invalid for February in a leap year ($year).")
          return 1
        fi
      else
        # Non-leap year
        if (( 10#$day > 28 )); then
          log_error "Error$varmsg: Day ($day) is invalid for February in a non-leap year ($year)."
          TODO+=("Error$varmsg: Day ($day) is invalid for February in a non-leap year ($year).")
          return 1
        fi
      fi
      ;;
    04|06|09|11) # April, June, September, November (30 days)
      if (( 10#$day > 30 )); then
        log_error "Error$varmsg: Day ($day) is invalid for month $month. Must be 30 or less."
        TODO+=("Error$varmsg: Day ($day) is invalid for month $month. Must be 30 or less.")
        return 1
      fi
      ;;
    *) # All other months (31 days) - regex already checked for 31 max
      ;;
  esac

  # Hour (00-23)
  if ! isInteger "$hour" || (( 10#$hour < 0 || 10#$hour > 23 )); then
    log_error "Error$varmsg: Hour ($hour) is invalid. Must be between 00 and 23."
    TODO+=("Error$varmsg: Hour ($hour) is invalid. Must be between 00 and 23.")
    return 1
  fi

  # Minute (00-59)
  if ! isInteger "$minute" || (( 10#$minute < 0 || 10#$minute > 59 )); then
    log_error "Error$varmsg: Minute ($minute) is invalid. Must be between 00 and 59."
    TODO+=("Error$varmsg: Minute ($minute) is invalid. Must be between 00 and 59.")
    return 1
  fi

  # Second (00-59)
  if ! isInteger "$second" || (( 10#$second < 0 || 10#$second > 59 )); then
    log_error "Error$varmsg: Second ($second) is invalid. Must be between 00 and 59."
    TODO+=("Error$varmsg: Second ($second) is invalid. Must be between 00 and 59.")
    return 1
  fi

  log_success "Success validate$varmsg: '$datetime_string' is a valid YYYY-MM-DD HH:MM:SS format."
  return 0
}

function checkGitRepositories() {
  dir=$1
  subdirs="$(getSubDirectories "$dir")"

  for dir in $subdirs; do
    if ! isDirectoryGitRepository "$dir"; then
      log_warn "$dir is not a git repository. You need to backup this directory by adding it to your snapshot utilities."
    fi
  done
}

function writeDatadirVariableOnEnvFile() {
  # _inherit = CreateDataDir

  if grep -q "^ODOO_DATADIR_SERVICE=" "$ENV_FILE"; then
    sed -i "s|^ODOO_DATADIR_SERVICE=.*|ODOO_DATADIR_SERVICE=$ODOO_DATADIR_SERVICE|" "$ENV_FILE"
  else
    cat <<-EOF >> "$ENV_FILE"
ODOO_DATADIR_SERVICE=$ODOO_DATADIR_SERVICE
EOF
  fi
}

function writeServiceNameVariableOnEnvFile() {
  if ! grep -q "^SERVICE_NAME=" "$ENV_FILE"; then
    cat <<-EOF >> "$ENV_FILE"

# # # # # # # # # # # # # # # # #
# DIRECTORIES                   #
# # # # # # # # # # # # # # # # #
SERVICE_NAME=$SERVICE_NAME
EOF
  fi
}

function writeLogDirVariableOnEnvFile() {
  if grep -q "^ODOO_LOG_DIR_SERVICE=" "$ENV_FILE"; then
    sed -i "s|^ODOO_LOG_DIR_SERVICE=.*|ODOO_LOG_DIR_SERVICE=$ODOO_LOG_DIR_SERVICE|" "$ENV_FILE"
  else
    cat <<-EOF >> "$ENV_FILE"
ODOO_LOG_DIR_SERVICE=$ODOO_LOG_DIR_SERVICE
EOF
  fi
}

function writeTextFile() {
  password=$1
  file=$2
  type=$3

  log_info "Writing $type to $file..."

  echo "$password" > "$file"
}

function checkRegistryConnection() {
    image_name=$1
    if [ -z "$image_name" ]; then return 0; fi

    registry=$(echo "$image_name" | cut -d/ -f1)

    # Basic heuristic to warn user if not logged in
    # This is not a blocker, just a warning
    # Skipped when .env has registry credentials: setup logs in with them into a
    # per-run DOCKER_CONFIG (see dockerLoginIsolated), not ~/.docker/config.json.
    if [[ "$registry" == *"index.docker.io"* ]] || [[ "$registry" != *"."* ]]; then
        # Docker Hub or official library
        if [ -z "$DOCKER_PUSHPULL_USERNAME" ] && ! grep -q "index.docker.io" ~/.docker/config.json 2>/dev/null; then
             log_warn "It seems you are not logged into Docker Hub. Please ensure you are logged in ('docker login') if the repository is private." >&2
        fi
        # A Docker Hub name (user/project) starts with the user, not with a registry address
        registry=""
    elif [[ "$registry" == *"ghcr.io"* ]]; then
         if [ -z "$DOCKER_PUSHPULL_USERNAME" ] && ! grep -q "ghcr.io" ~/.docker/config.json 2>/dev/null; then
             log_warn "It seems you are not logged into GitHub Container Registry. Please ensure you are logged in." >&2
         fi
    elif [[ "$registry" == *"gitlab.com"* ]]; then
         if [ -z "$DOCKER_PUSHPULL_USERNAME" ] && ! grep -q "gitlab.com" ~/.docker/config.json 2>/dev/null; then
             log_warn "It seems you are not logged into GitLab Registry. Please ensure you are logged in." >&2
         fi
    else
        local error_message="Cannot determine the registry provider. Please check your DOCKER_IMAGE_NAME in .env file."
        log_error "$error_message" >&2
        TODO+=("$error_message")
        return 1
    fi
    # Proceed anyway, checking "if connection is already successful" implies we trust the environment or just try.
    log_info "Registry connection check passed (soft check)." >&2
    echo "$registry"
}

# Per-run Docker client config dir (DOCKER_CONFIG).
# Every deployment on one VPS runs docker as the same $REPOSITORY_OWNER and so
# shares ~/.docker/config.json. Parallel setups (e.g. batch "Setup Me!") then
# race: one run's `docker login` overwrites another's registry token and one
# run's `docker logout` wipes it mid-pull, giving "access forbidden".
# Each run logs in into its own temp dir instead, removed on exit.
ISOLATED_DOCKER_CONFIG=""

function cleanupIsolatedDockerConfig() {
    if [ -n "$ISOLATED_DOCKER_CONFIG" ] && [ -d "$ISOLATED_DOCKER_CONFIG" ]; then
        rm -rf "$ISOLATED_DOCKER_CONFIG"
    fi
    ISOLATED_DOCKER_CONFIG=""
}

function createIsolatedDockerConfig() {
    cleanupIsolatedDockerConfig
    ISOLATED_DOCKER_CONFIG=$(sudo -u "$REPOSITORY_OWNER" mktemp -d -t depcon-docker-config.XXXXXX)
    trap cleanupIsolatedDockerConfig EXIT

    # Keep CLI plugins (compose, buildx) installed per-user under ~/.docker
    # resolvable, since docker looks them up in $DOCKER_CONFIG/cli-plugins.
    local owner_home
    owner_home=$(eval echo "~$REPOSITORY_OWNER")
    if [ -d "$owner_home/.docker/cli-plugins" ]; then
        sudo -u "$REPOSITORY_OWNER" ln -s "$owner_home/.docker/cli-plugins" "$ISOLATED_DOCKER_CONFIG/cli-plugins"
    fi
}

# Run a command as $REPOSITORY_OWNER, using the per-run DOCKER_CONFIG if one
# was created. Leading VAR=value arguments are passed through `env`.
function runAsOwnerWithDockerConfig() {
    local -a env_args=()
    if [ -n "$ISOLATED_DOCKER_CONFIG" ]; then
        env_args+=("DOCKER_CONFIG=$ISOLATED_DOCKER_CONFIG")
    fi
    sudo -u "$REPOSITORY_OWNER" env "${env_args[@]}" "$@"
}

# Usage: dockerLoginIsolated <registry, empty for Docker Hub> <username> <password>
function dockerLoginIsolated() {
    createIsolatedDockerConfig
    printf '%s' "$3" | runAsOwnerWithDockerConfig docker login ${1:+"$1"} -u "$2" --password-stdin
}

# Host-wide limit on parallel registry pulls. Batch "Setup Me!" runs many
# setups at once on one VPS, and that many simultaneous `docker compose pull`
# make the registry (GitLab) answer 429 Too Many Requests. Each pull takes one
# of DOCKER_PULL_MAX_PARALLEL slots, a flock on /run/lock/depcon-docker-pull.<n>.lock,
# and waits for a free one. The kernel frees a slot when its holder exits,
# even on crash or kill -9.
DOCKER_PULL_SLOT_FD=""

function readEnvSetting() {  # usage: readEnvSetting <KEY> <default>
    local value
    value=$(grep "^$1=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | tail -n 1 | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//' || true)
    echo "${value:-$2}"
}

function acquireDockerPullSlot() {
    local max_parallel timeout waited=0 slot fd
    max_parallel=$(readEnvSetting DOCKER_PULL_MAX_PARALLEL 2)
    timeout=$(readEnvSetting DOCKER_PULL_SLOT_TIMEOUT 3600)
    [[ "$max_parallel" =~ ^[1-9][0-9]*$ ]] || max_parallel=2
    [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=3600

    while true; do
        for ((slot = 1; slot <= max_parallel; slot++)); do
            exec {fd}>"/run/lock/depcon-docker-pull.$slot.lock"
            if flock -n "$fd"; then
                DOCKER_PULL_SLOT_FD=$fd
                log_info "Got docker pull slot $slot of $max_parallel on this host."
                return 0
            fi
            { exec {fd}>&-; } 2>/dev/null
        done
        if [ "$waited" -eq 0 ]; then
            log_info "All $max_parallel docker pull slots on this host are busy. Waiting for one to free up..."
        fi
        if [ "$waited" -ge "$timeout" ]; then
            log_error "Timed out after ${timeout}s waiting for a docker pull slot."
            return 1
        fi
        sleep 5
        waited=$((waited + 5))
    done
}

function releaseDockerPullSlot() {
    if [ -n "$DOCKER_PULL_SLOT_FD" ]; then
        { exec {DOCKER_PULL_SLOT_FD}>&-; } 2>/dev/null
        DOCKER_PULL_SLOT_FD=""
    fi
}

# `docker compose pull` inside a pull slot. Retries with growing backoff (plus
# jitter, so waiting runs don't retry in lockstep) only on rate limiting (429)
# and transient network errors; auth errors (401/403) fail at once.
function dockerComposePullThrottled() {
    local max_attempts=5 attempt rc delay pull_log
    pull_log=$(mktemp)
    acquireDockerPullSlot || { rm -f "$pull_log"; return 1; }
    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        # The child must not inherit the slot fd, or a lingering child would keep the slot.
        runAsOwnerWithDockerConfig docker compose pull {DOCKER_PULL_SLOT_FD}>&- 2>&1 | tee "$pull_log"
        rc=${PIPESTATUS[0]}
        if [ "$rc" -eq 0 ]; then
            break
        fi
        if [ "$attempt" -lt "$max_attempts" ] && grep -qiE '429|too many requests|toomanyrequests|rate limit|i/o timeout|TLS handshake timeout|connection reset|502 Bad Gateway|503 Service Unavailable|504 Gateway' "$pull_log"; then
            delay=$((30 * attempt + RANDOM % 15))
            log_warn "Pull hit a rate limit or a transient network error (attempt $attempt/$max_attempts). Retrying in ${delay}s..."
            sleep "$delay"
        else
            break
        fi
    done
    releaseDockerPullSlot
    rm -f "$pull_log"
    return "$rc"
}

function prepareOdooSources() {
  if isSubDirectoryExists "$GIT_DIR" "" "No directories found inside $GIT_DIR. That means no Odoo custom module will be added to your Odoo image."; then
    checkGitRepositories "$GIT_DIR"
  fi

  local ENABLE_MULTI_DEPLOYMENT
  ENABLE_MULTI_DEPLOYMENT=$(grep "^ENABLE_MULTI_DEPLOYMENT=" "$PATH_TO_ODOO/.env" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')

  local only_one_arg="only-one"
  if [[ "$ENABLE_MULTI_DEPLOYMENT" =~ ^([yY][eE][sS]|[yY]|1|true|TRUE)$ ]]; then
    only_one_arg=""
  fi

  if isSubDirectoryExists "$ODOO_BASE_DIR" "Please clone your odoo-base repository inside the odoo-base directory" "" "$only_one_arg"; then
    checkGitRepositories "$ODOO_BASE_DIR"

    ACTIVE_BASE_PATH=$(grep "^ACTIVE_ODOO_BASE_PATH=" "$PATH_TO_ODOO/.env" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
    if [ -n "$ACTIVE_BASE_PATH" ] && [ -d "$PATH_TO_ODOO/odoo-base/$ACTIVE_BASE_PATH" ]; then
      ODOO_BASE_DIRECTORY="$PATH_TO_ODOO/odoo-base/$ACTIVE_BASE_PATH"
    elif [ -n "$ACTIVE_BASE_PATH" ] && [ -d "$PATH_TO_ODOO/$ACTIVE_BASE_PATH" ]; then
      ODOO_BASE_DIRECTORY="$PATH_TO_ODOO/$ACTIVE_BASE_PATH"
    else
      ODOO_BASE_DIRECTORY=$(find $ODOO_BASE_DIR -mindepth 1 -maxdepth 1 -type d -print -quit)
    fi

    log_info "Add execute permission to odoo-bin binary"
    chmod +x "$ODOO_BASE_DIRECTORY"/odoo-bin

    if ! isFileExists "$REQUIREMENTS_FILE" "Please copy your requirements.txt file from your 'odoo-base' or create the file by following the requirements.txt.example file."; then
      if [ "$mode_number" -eq 1 ]; then
        log_info "Copying $REQUIREMENTS_FILE file..."
        cp "$ODOO_BASE_DIRECTORY/requirements.txt" "$REQUIREMENTS_FILE"
        chown "$REPOSITORY_OWNER:$REPOSITORY_OWNER" "$REQUIREMENTS_FILE"
        log_success "$REQUIREMENTS_FILE file copied."
      else
        log_error "You need to copy your requirements.txt file from your 'odoo-base' or create the file by following the requirements.txt.example file."
        TODO+=("You need to copy your requirements.txt file from your 'odoo-base' or create the file by following the requirements.txt.example file.")
      fi
    fi
  fi
}

function show_usage() {
  echo -e "\nUsage: ./setup.sh [SETUP_MODE] [ENFORCE_BUILD_MODE]\n"
  echo "Arguments:"
  echo "  SETUP_MODE          - Optional. Use 'auto' to bypass confirmation prompts."
  echo "  ENFORCE_BUILD_MODE  - Optional. Override the mode set in .env (1=Dev, 2=Builder, 3=Prod)."
  echo ""
  echo "Note: When ENFORCE_BUILD_MODE is set to '2', registry credentials (DOCKER_PUSHPULL_USERNAME, DOCKER_PUSH_KEY, DOCKER_PULL_KEY) must be set in the .env file."
  echo ""
  echo "Example:"
  echo "  ./setup.sh auto 2"
  echo -e "===================================================================\n"
}

function validateServiceName() {
  # SERVICE_NAME (the deployment folder name) is used in /etc/cron.d,
  # /etc/sudoers.d and /etc/logrotate.d file names. cron and sudo silently
  # ignore files whose name has a character outside [A-Za-z0-9_-] (e.g. '.'),
  # so those jobs and rules would never take effect. Refuse such names.
  if [[ ! "$SERVICE_NAME" =~ ^[A-Za-z0-9_-]+$ ]]; then
    log_error "Invalid deployment folder name: '$SERVICE_NAME' ($PATH_TO_ODOO)."
    log_error "Only letters, digits, '_' and '-' are allowed: cron and sudo ignore files named with other characters (such as '.')."
    log_error "Rename the folder, for example to '$CRON_SERVICE_NAME', then re-run setup.sh."
    exit 1
  fi
}

function main() {
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    show_usage
    exit 0
  fi

  # Self-elevate to root if not already
  if [ "$(id -u)" -ne 0 ]; then
      log_info "Elevating permissions to root..."
      # shellcheck disable=SC2093
      exec sudo "$0" "$@"
      log_error "Failed to elevate to root. Please run with sudo." # This will only run if exec fails
      exit 1
  fi

  validateServiceName

  local SETUP_MODE="$1"
  local ENFORCE_BUILD_MODE="$2"

  if [ "$SETUP_MODE" = "-y" ] || [ "$SETUP_MODE" = "--yes" ]; then
    SETUP_MODE="auto"
  fi
  if [ "$SETUP_MODE" = "auto" ] || [ "$ENFORCE_BUILD_MODE" = "-y" ] || [ "$ENFORCE_BUILD_MODE" = "--yes" ] || [ ! -t 0 ] || [ -n "$VSCODE_PID" ]; then
    IS_NON_INTERACTIVE=true
  fi
  export SETUP_MODE IS_NON_INTERACTIVE

  echo -e "\n==================================================================="
  echo "Path for working directory : $REPOSITORY_DIRPATH"
  echo "Deployment name will be    : $SERVICE_NAME"
  echo -e "===================================================================\n"

  local DOCKER_REGISTRY_PROVIDER

  if [ "$SETUP_MODE" != "auto" ] && [ "$IS_NON_INTERACTIVE" != true ]; then
    read -rp "Press enter key to continue..."
  fi

  "$REPOSITORY_DIRPATH/scripts/update-env-file.sh"

  local DOCKER_PUSHPULL_USERNAME
  local DOCKER_PUSH_KEY
  local DOCKER_PULL_KEY

  DOCKER_PUSHPULL_USERNAME=$(grep "^DOCKER_PUSHPULL_USERNAME=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  DOCKER_PUSH_KEY=$(grep "^DOCKER_PUSH_KEY=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  DOCKER_PULL_KEY=$(grep "^DOCKER_PULL_KEY=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')

  if [ -z "$ENFORCE_BUILD_MODE" ]; then
    DOCKER_BUILD_MODE=$(grep "^DOCKER_BUILD_MODE=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
  else
    DOCKER_BUILD_MODE="$ENFORCE_BUILD_MODE"
    if [ -z "$DOCKER_PUSHPULL_USERNAME" ] && [ "$DOCKER_BUILD_MODE" = "2" ]; then
      log_error "Docker pushpull username is required in .env when enforcing build mode."
      show_usage
      exit 1
    fi
    if [ -z "$DOCKER_PUSH_KEY" ] && [ "$DOCKER_BUILD_MODE" = "2" ]; then
      log_error "Docker push key is required in .env when enforcing build mode."
      show_usage
      exit 1
    fi
    if [ -z "$DOCKER_PULL_KEY" ] && [ "$DOCKER_BUILD_MODE" = "2" ]; then
      log_error "Docker pull key is required in .env when enforcing build mode."
      show_usage
      exit 1
    fi
  fi

  if [ -z "$DOCKER_BUILD_MODE" ]; then
    mode_selection=$(selectMode)
  else
      # Map old values or just use what we have if it matches "1 Development" etc.
      # For backward compatibility or direct env usage, we assume strict values or we map 1 -> Development
    if [ "$DOCKER_BUILD_MODE" == "1" ]; then mode_selection="1 Development"; fi
    if [ "$DOCKER_BUILD_MODE" == "2" ]; then mode_selection="2 Builder"; fi
    if [ "$DOCKER_BUILD_MODE" == "3" ]; then mode_selection="3 Production"; fi
  fi

  mode_number=$(echo "$mode_selection" | awk '{print $1}')
  mode_name=$(echo "$mode_selection" | cut -d ' ' -f 2-)

  echo -e "\n==================================================================="

  isDockerInstalled
  isLogRotateInstalled
  isJqInstalled

  if [ "$mode_number" -ne 2 ]; then
    isUserExist "$ODOO_LINUX_USER" 8069
    setupAutoDevops
    installDockerServiceRestartorScript
  fi

  if [ "$SETUP_MODE" != "auto" ] && [ "$IS_NON_INTERACTIVE" != true ]; then
    read -rp "❓ Do you want to renew odoo-shell and odoo-module-upgrade scripts? [y/N] : " response

    if [[ "$response" =~ ^([yY][eE][sS]|[yY])+$ ]]; then
      createOdooUtilitiesFromEntrypoint "shell"
      createOdooUtilitiesFromEntrypoint "module-upgrade"
      createOdooUtilitiesFromEntrypoint "registry-reload"
    fi
  else
    createOdooUtilitiesFromEntrypoint "shell"
    createOdooUtilitiesFromEntrypoint "module-upgrade"
    createOdooUtilitiesFromEntrypoint "registry-reload"
  fi

  echo -e "\n==================================================================="
  log_info "This script will run in $mode_name Mode."
  log_info "Checking the necessary files and directories..."
  echo "==================================================================="

  generateDockerComposeAndDockerfile

  if isFileExists "$ENV_FILE" "Please create a .env file by folowing the .env.example file."; then
    writeServiceNameVariableOnEnvFile

    if [ "$mode_number" -ne 2 ]; then
      createLogDir
      createDataDir

      DB_HOST=$(grep 'DB_HOST' $ENV_FILE | grep -v '#' | grep -o 'DB_HOST=\([^)]*\)' | sed 's/DB_HOST=//')

      DB_REGENERATE_SECRETS=$(grep 'DB_REGENERATE_SECRETS' $ENV_FILE | grep -v '#' | grep -o 'DB_REGENERATE_SECRETS=\([^)]*\)' | sed 's/DB_REGENERATE_SECRETS=//')
      if [ "$DB_REGENERATE_SECRETS" == "Y" ]; then
        log_info "Regenerate Postgres secrets..."
        generatePostgresSecrets "$DB_REGENERATE_SECRETS"
        sed -i "s/DB_REGENERATE_SECRETS=Y/DB_REGENERATE_SECRETS=N/" "$ENV_FILE"
      fi

      if [ "$DB_HOST" == "" ] || [ "$DB_HOST" == "localhost" ]; then
        if isPostgresInstalled; then
          installPostgresRestartorScript
        fi
      else
        log_warn "DB_HOST found on .env file. That means you have a separate postgresql server."
        if [ "$DB_REGENERATE_SECRETS" != "Y" ]; then
          log_warn "Please make sure that the postgresql server is running and the user and password are setup successfully. See '.secrets' directory to setup the username and password of your postgres user."
        fi
      fi

      checkImportantEnvVariable "PORT" $ENV_FILE
      checkImportantEnvVariable "GEVENT_PORT" $ENV_FILE
      checkImportantEnvVariable "ADMIN_PASSWD" $ENV_FILE
      checkImportantEnvVariable "ADDONS_PATH" $ENV_FILE
    fi

    checkImportantEnvVariable "PYTHON_VERSION" $ENV_FILE
    checkImportantEnvVariable "WKHTMLTOPDF_DIRECT_DOWNLOAD_URL" $ENV_FILE
  fi

  if [ "$mode_number" -ne 2 ]; then
    ODOO_ADMIN_PASSWD=$(grep "^ADMIN_PASSWD=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    ODOO_ADDONS_PATH=$(grep "^ADDONS_PATH=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')

    if [ -n "$ODOO_ADMIN_PASSWD" ] && [ -n "$ODOO_ADDONS_PATH" ]; then
      log_info "Updating odoo.conf file..."
      "$REPOSITORY_DIRPATH/scripts/update-odoo-config.sh"
    else
      log_error "You need to fill ADMIN_PASSWD and ADDONS_PATH variables in your .env file."
    fi
  fi

  isFileExists "$DOCKER_COMPOSE_FILE" "Please create a docker-compose.yml file by following the docker-compose.yml.example file." || true

  # Extract ODOO_IMAGE_NAME early as it's used in 2 and 3
  ODOO_IMAGE_NAME=$(grep "^ODOO_IMAGE_NAME=" "$ENV_FILE" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')

  if isFileExists "$ODOO_CONF_FILE" "Please create an odoo.conf file by following the odoo.conf.example file."; then
    checkAddonsPathOnOdooConfFile
  fi

  prepareOdooSources

  # MODE 1: DEVELOPMENT or MODE 2: BUILDER
  if [ "$mode_number" -eq 1 ] || [ "$mode_number" -eq 2 ]; then
    ODOO_IMAGE_NAME=$(grep "^ODOO_IMAGE_NAME=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    if [ "$mode_number" -eq 1 ]; then
      CURRENT_IMAGE_VERSION=$(grep "^CURRENT_IMAGE_VERSION=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
      export CURRENT_IMAGE_VERSION
      if [ -n "$ODOO_IMAGE_NAME" ]; then
        export ODOO_IMAGE_NAME
        if [ -n "$CURRENT_IMAGE_VERSION" ]; then
          log_info "Using automated tag: ${ODOO_IMAGE_NAME}:${CURRENT_IMAGE_VERSION}"
        fi
      fi
    else
      NEXT_IMAGE_VERSION=$(grep "^NEXT_IMAGE_VERSION=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
      export CURRENT_IMAGE_VERSION=$NEXT_IMAGE_VERSION
      if [ -n "$ODOO_IMAGE_NAME" ]; then
        export ODOO_IMAGE_NAME
        if [ -n "$NEXT_IMAGE_VERSION" ]; then
          log_info "Using automated tag: ${ODOO_IMAGE_NAME}:${NEXT_IMAGE_VERSION}"
        fi
      fi
    fi

    # Builder Mode Specifics
    if [ "$mode_number" -eq 2 ]; then
      if [ -z "$ODOO_IMAGE_NAME" ]; then
        log_error "ODOO_IMAGE_NAME variable is not set in your .env file. Builder mode requires this."
        TODO+=("Please set the ODOO_IMAGE_NAME variable in your .env file.")
      else
        log_success "ODOO_IMAGE_NAME variable is set to $ODOO_IMAGE_NAME"
        DOCKER_REGISTRY_PROVIDER=$(checkRegistryConnection "$ODOO_IMAGE_NAME")
      fi
    fi

  # MODE 3: PRODUCTION
  elif [ "$mode_number" -eq 3 ]; then
    CURRENT_IMAGE_VERSION=$(grep "^CURRENT_IMAGE_VERSION=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    if [ -z "$ODOO_IMAGE_NAME" ]; then
      log_error "ODOO_IMAGE_NAME variable is not set in your .env file. Production mode requires this to pull the image."
      TODO+=("Please set the ODOO_IMAGE_NAME variable in your .env file.")
    else
      log_success "ODOO_IMAGE_NAME variable is set to $ODOO_IMAGE_NAME"
      DOCKER_REGISTRY_PROVIDER=$(checkRegistryConnection "$ODOO_IMAGE_NAME")
    fi
  fi

  if [ "$mode_number" -ne 2 ]; then
    "$REPOSITORY_DIRPATH/scripts/installer/install-backupdata.sh"
    "$REPOSITORY_DIRPATH/scripts/installer/install-deploy_release_candidate.sh"
    "$REPOSITORY_DIRPATH/scripts/installer/install-restore_backupdata.sh"
    "$REPOSITORY_DIRPATH/scripts/installer/install-dump_database.sh"
    "$REPOSITORY_DIRPATH/scripts/installer/install-export_filestore.sh"
    "$REPOSITORY_DIRPATH/scripts/installer/install-databasecloner.sh"

    ENABLE_SNAPSHOT=$(grep "^ENABLE_SNAPSHOT=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    ODOO_DB_NAME=$(grep "^DB_NAME=" "$REPOSITORY_DIRPATH/.env" | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    if [ -n "$ENABLE_SNAPSHOT" ] && [ -n "$ODOO_DB_NAME" ]; then
      "$REPOSITORY_DIRPATH/scripts/installer/install-snapshot.sh"

      local remote_host remote_user remote_port remote_key owner_home
      remote_host=$(grep "^SNAPSHOT_REMOTE_HOST=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
      if [ -n "$remote_host" ]; then
        remote_user=$(grep "^SNAPSHOT_REMOTE_USER=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
        remote_port=$(grep "^SNAPSHOT_REMOTE_PORT=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
        remote_key=$(grep "^SNAPSHOT_REMOTE_KEY=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
        [ -z "$remote_port" ] && remote_port="22"
        owner_home=$(eval echo "~$REPOSITORY_OWNER")
        remote_key="${remote_key/#\~/$owner_home}"

        if [ -n "$remote_key" ] && [ -f "$remote_key" ]; then
          if ! ssh -i "$remote_key" -p "$remote_port" -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$remote_user@$remote_host" "true" 2>/dev/null; then
            log_warn "Secondary VPS SSH Key not yet verified for $remote_user@$remote_host. Please add '$remote_key.pub' to ~/.ssh/authorized_keys on the Secondary VPS."
          else
            setupValidatorDocker "$remote_host" "$remote_user" "$remote_port" "$remote_key"
          fi
        fi
      else
        if [ -x "$REPOSITORY_DIRPATH/scripts/setup-validator-docker.sh" ]; then
          remote_user=$(grep "^SNAPSHOT_REMOTE_USER=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
          local git_check_args=(--local --check-git --create-key)
          local git_check_user="$(id -un)"
          if [ -n "$remote_user" ] && id "$remote_user" >/dev/null 2>&1; then
            git_check_args+=(-u "$remote_user")
            git_check_user="$remote_user"
          fi
          checkValidatorGitAccess "$git_check_user (local)" "sudo ./scripts/setup-validator-docker.sh ${git_check_args[*]}" \
            "$REPOSITORY_DIRPATH/scripts/setup-validator-docker.sh" "${git_check_args[@]}" || true
        fi
      fi
    else
      "$REPOSITORY_DIRPATH/scripts/installer/uninstall-snapshot.sh"
      log_warn "snapshot utility is not installed. Please fill ENABLE_SNAPSHOT and DB_NAME variables in your .env file, then re-run this install script to install snapshot utility."
    fi

    local prd_remote_host prd_remote_user prd_remote_port prd_remote_key prd_ssh_path
    prd_remote_host=$(grep "^PRD_SSH_HOST=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
    if [ -n "$prd_remote_host" ]; then
      prd_remote_user=$(grep "^PRD_SSH_USER=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
      prd_remote_port=$(grep "^PRD_SSH_PORT=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
      prd_remote_key=$(grep "^PRD_SSH_KEY=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
      prd_ssh_path=$(grep "^PRD_SSH_PATH=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2- | sed 's/[[:space:]]*#.*//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//')
      [ -z "$prd_remote_port" ] && prd_remote_port="22"
      owner_home=$(eval echo "~$REPOSITORY_OWNER")
      prd_remote_key="${prd_remote_key/#\~/$owner_home}"

      if [ -z "$prd_remote_user" ]; then
        log_warn "PRD_SSH_USER is not set in .env while PRD_SSH_HOST is '$prd_remote_host'."
      elif [ -z "$prd_remote_key" ] || [ ! -f "$prd_remote_key" ]; then
        log_warn "Production VPS SSH Key not found at '${prd_remote_key:-<empty>}' for $prd_remote_user@$prd_remote_host:$prd_remote_port. Please run Provision Cross-VPS SSH."
      elif ! ssh -i "$prd_remote_key" -p "$prd_remote_port" -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$prd_remote_user@$prd_remote_host" "true" 2>/dev/null; then
        log_warn "Production VPS SSH connection failed for $prd_remote_user@$prd_remote_host:$prd_remote_port. Please add '$prd_remote_key.pub' to ~/.ssh/authorized_keys on the Production VPS."
      else
        log_success "Production VPS SSH connection verified ($prd_remote_user@$prd_remote_host:$prd_remote_port)."
        if [ -n "$prd_ssh_path" ]; then
          local prd_svc
          prd_svc=$(basename "$prd_ssh_path")
          if ! ssh -i "$prd_remote_key" -p "$prd_remote_port" -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$prd_remote_user@$prd_remote_host" \
            "sudo -n -l 2>/dev/null | grep -qE 'NOPASSWD:.*(ALL|export_filestore-${prd_svc}|export_filestore\.sh)'" 2>/dev/null; then
            log_warn "Production VPS user '$prd_remote_user' does not have passwordless sudo access for export_filestore-${prd_svc} on $prd_remote_host. Set PRD_SSH_USER to a permitted user (e.g. devops) or run Provision Cross-VPS SSH."
          else
            log_success "Production VPS user '$prd_remote_user' has passwordless sudo access for export_filestore-${prd_svc}."
          fi
        fi
      fi
    fi

    "$REPOSITORY_DIRPATH/scripts/installer/install_sudoers.sh"

    ENABLE_VSCODE_SERVER=$(grep "^ENABLE_VSCODE_SERVER=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    if [[ "$ENABLE_VSCODE_SERVER" =~ ^([yY][eE][sS]|[yY]|1|true|TRUE)$ ]]; then
      "$REPOSITORY_DIRPATH/scripts/installer/install-code_server.sh"
    else
      log_warn "vscode_server utility is not installed. Please set ENABLE_VSCODE_SERVER=Y in your .env file to install VSCode Server. Please ignore this warning if the vscode server is already installed using other deployments."
      log_warn "To enable the function to restart vscode on this deployment, you need to setup vscode server."
    fi

    ENABLE_MULTI_DEPLOYMENT=$(grep "^ENABLE_MULTI_DEPLOYMENT=" "$REPOSITORY_DIRPATH/.env" 2>/dev/null | cut -d "=" -f 2 | sed 's/^[[:space:]\n]*//g' | sed 's/[[:space:]\n]*$//g')
    if [[ "$ENABLE_MULTI_DEPLOYMENT" =~ ^([yY][eE][sS]|[yY]|1|true|TRUE)$ ]]; then
      log_info "Multi-deployment mode enabled. Verifying deployments/ directory..."
      if [ ! -d "$REPOSITORY_DIRPATH/deployments" ]; then
        mkdir -p "$REPOSITORY_DIRPATH/deployments/deployment.example"
        cp "$REPOSITORY_DIRPATH/deployments/deployment.example/.env.example" "$REPOSITORY_DIRPATH/deployments/deployment.example/.env" 2>/dev/null || true
        cp "$REPOSITORY_DIRPATH/deployments/deployment.example/requirements.txt.example" "$REPOSITORY_DIRPATH/deployments/deployment.example/requirements.txt" 2>/dev/null || true
        log_success "Initialized deployments/deployment.example profile directory."
      fi
    fi
  fi

  # Check if there are any TODOs. If no todos (true) run the completion script.
  if printTodo; then
    echo
    echo
    log_success "Configuration complete."

    if [ "$mode_number" -eq 1 ]; then
        log_info "MODE: DEVELOPMENT"
        log_info "1. Building image..."
        if sudo -u "$REPOSITORY_OWNER" CURRENT_IMAGE_VERSION="$CURRENT_IMAGE_VERSION" ODOO_IMAGE_NAME="$ODOO_IMAGE_NAME" docker compose build; then
            log_success "Image built successfully."
            log_info "Now run: 'docker compose up -d'"
        else
            log_error "Build failed."
            exit 1
        fi

    elif [ "$mode_number" -eq 2 ]; then
        log_info "MODE: BUILDER"

        local did_push_login=false
        if [ -n "$DOCKER_PUSHPULL_USERNAME" ] && [ -n "$DOCKER_PUSH_KEY" ]; then
            log_info "0. Logging in to registry for push..."
            if dockerLoginIsolated "$DOCKER_REGISTRY_PROVIDER" "$DOCKER_PUSHPULL_USERNAME" "$DOCKER_PUSH_KEY"; then
                log_success "Docker login for push successful."
                did_push_login=true
            else
                log_error "Failed to log in to Docker registry for push."
                exit 1
            fi
        fi

        log_info "1. Building image..."
        if runAsOwnerWithDockerConfig CURRENT_IMAGE_VERSION="$CURRENT_IMAGE_VERSION" ODOO_IMAGE_NAME="$ODOO_IMAGE_NAME" docker compose build; then
            log_success "Image built successfully."
        else
            log_error "Build failed."
            if [ "$did_push_login" = true ]; then
                log_info "Removing temporary registry credentials..."
                cleanupIsolatedDockerConfig
            fi
            exit 1
        fi

        log_info "2. Verifying and extracting versions..."
        # Use the built image (ODOO_IMAGE_NAME or Service Name default)
        TARGET_IMAGE="${ODOO_IMAGE_NAME:-$SERVICE_NAME}:${NEXT_IMAGE_VERSION:-latest}"

        log_info "Running version checks on $TARGET_IMAGE..."


        log_info "3. Pushing image to $TARGET_IMAGE..."
        if runAsOwnerWithDockerConfig docker push "$TARGET_IMAGE"; then
            log_success "Image pushed successfully!"

            # Dual Tagging: If we pushed a specific version, also update 'latest'
            if [ -n "$NEXT_IMAGE_VERSION" ] && [ "$NEXT_IMAGE_VERSION" != "latest" ]; then
                BASIC_IMAGE_NAME="${TARGET_IMAGE%:*}"
                LATEST_TAG="${BASIC_IMAGE_NAME}:latest"
                log_info "Dual Tagging: Also pushing $LATEST_TAG..."

                if runAsOwnerWithDockerConfig docker tag "$TARGET_IMAGE" "$LATEST_TAG"; then
                    if runAsOwnerWithDockerConfig docker push "$LATEST_TAG"; then
                        log_success "Latest tag pushed successfully!"
                    else
                        log_warn "Failed to push 'latest' tag. Detailed error above."
                    fi
                else
                    log_error "Failed to create 'latest' tag."
                fi
            fi

            log_info "4. Bumping image version..."
            if sudo -u "$REPOSITORY_OWNER" ./scripts/bump_image_version.sh; then
                log_success "Image version bump completed!"
            else
                log_error "Failed to bump image version."
                if [ "$did_push_login" = true ]; then
                    log_info "Removing temporary registry credentials..."
                    cleanupIsolatedDockerConfig
                fi
                exit 1
            fi

            if [ "$did_push_login" = true ]; then
                log_info "Removing temporary registry credentials..."
                cleanupIsolatedDockerConfig
            fi
        else
            log_error "Detailed push error usually involves authentication or permission."
            log_error "Failed to push image."
            if [ "$did_push_login" = true ]; then
                log_info "Removing temporary registry credentials..."
                cleanupIsolatedDockerConfig
            fi
            exit 1
        fi

    elif [ "$mode_number" -eq 3 ]; then
        log_info "MODE: PRODUCTION"

        local did_pull_login=false
        if [ -n "$DOCKER_PUSHPULL_USERNAME" ] && [ -n "$DOCKER_PULL_KEY" ]; then
            log_info "0. Logging in to registry for pull..."
            if dockerLoginIsolated "$DOCKER_REGISTRY_PROVIDER" "$DOCKER_PUSHPULL_USERNAME" "$DOCKER_PULL_KEY"; then
                log_success "Docker login for pull successful."
                did_pull_login=true
            else
                log_error "Failed to log in to Docker registry for pull."
                exit 1
            fi
        fi

        log_info "1. Pulling image $ODOO_IMAGE_NAME:${CURRENT_IMAGE_VERSION}..."
        if dockerComposePullThrottled; then
            log_success "Image pulled successfully."
            log_info "Now run: 'docker compose up -d'"
            if [ "$did_pull_login" = true ]; then
                log_info "Removing temporary registry credentials..."
                cleanupIsolatedDockerConfig
            fi
        else
            log_error "Pull failed."
            if [ "$did_pull_login" = true ]; then
                log_info "Removing temporary registry credentials..."
                cleanupIsolatedDockerConfig
            fi
            exit 1
        fi
    fi

    exit 0
  else
    exit 1
  fi
}

main "$@"

#!/usr/bin/env bash
set -e
# Category: Library
# Description: Shared psql runner for scripts that read or change an Odoo database.
# Usage: source scripts/lib/odoo_utils.sh && source scripts/lib/psql_utils.sh
# Dependencies: odoo_utils.sh, sudo, psql (local database) or docker (remote database)

# Runs psql against the database server of this deployment. Needs PATH_TO_ODOO and root.
# Pass SQL on stdin when it uses psql variables (-v name=value): psql ignores them with -c.
function run_psql() {
  local env_file="$PATH_TO_ODOO/.env"
  local db_host db_port
  db_host=$(_read_env_var "$env_file" "DB_HOST")
  db_port=$(_read_env_var "$env_file" "DB_PORT")
  : "${db_port:=5432}"

  if [ -z "$db_host" ] || [ "$db_host" = "localhost" ]; then
    # The port matters: a host can run two PostgreSQL clusters that hold the same database name.
    sudo -u postgres psql -X -p "$db_port" "$@"
    return
  fi

  local db_user db_pass docker_net
  db_user=$(_read_env_var "$env_file" "ACTIVE_DB_USER")
  [ -n "$db_user" ] || db_user=$(cat "$PATH_TO_ODOO/.secrets/db_user")
  db_pass=$(cat "$PATH_TO_ODOO/.secrets/db_password")
  docker_net=$(_read_env_var "$env_file" "DOCKER_NETWORK_MODE")
  : "${docker_net:=host}"
  PGPASSWORD="$db_pass" docker run -i --rm --network="${docker_net%%,*}" -e PGPASSWORD postgres \
    psql -X -h "$db_host" -p "$db_port" -U "$db_user" "$@"
}

# Succeeds when the database exists. The name must already be validated by the caller.
function database_exists() {
  run_psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$1'" </dev/null | grep -qx "1"
}

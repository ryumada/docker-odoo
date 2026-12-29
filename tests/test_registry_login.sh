#!/usr/bin/env bash
set -o pipefail
# Category: Test
# Description: The registry login of setup.sh (checkRegistryConnection, dockerLoginIsolated): GitHub, GitLab and
#              Docker Hub images each log in to the right registry. A Docker Hub name (user/project) has no registry
#              address, so `docker login` must get none.
# Usage: ./tests/test_registry_login.sh
# Dependencies: bash, sed
#
# Safe on a real machine: only functions of setup.sh run, with a fake docker and sudo, inside one mktemp folder.

readonly C_RESET="\033[0m" C_PASS="\033[0;32m" C_FAIL="\033[0;31m"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SETUP="${SETUP_SH:-$REPO/setup.sh}"
passed=0 failed=0
pass() { echo -e "${C_PASS}  [PASS] $1${C_RESET}"; passed=$((passed + 1)); }
fail() { echo -e "${C_FAIL}  [FAIL] $1${C_RESET}"; failed=$((failed + 1)); }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi; }

T=$(mktemp -d "${TMPDIR:-/tmp}/test_registry_login.XXXXXX") || exit 3
trap 'rm -rf "$T"' EXIT
export OUT="$T" TMPDIR="$T" HOME="$T"
mkdir "$T/bin"
cat > "$T/bin/docker" <<'SH'
#!/usr/bin/env bash
printf '[%s]' "$@" > "$OUT/args"
cat > "$OUT/key"
SH
cat > "$T/bin/sudo" <<'SH'
#!/usr/bin/env bash
[ "$1" = -u ] && shift 2
exec "$@"
SH
chmod +x "$T/bin/docker" "$T/bin/sudo"
PATH="$T/bin:$PATH"

for name in checkRegistryConnection cleanupIsolatedDockerConfig createIsolatedDockerConfig runAsOwnerWithDockerConfig dockerLoginIsolated; do
  sed -n "/^function $name() {/,/^}/p" "$SETUP"
done > "$T/functions.sh"
# shellcheck source=/dev/null
source "$T/functions.sh"
log_info() { :; }; log_warn() { :; }; log_error() { :; }
# shellcheck disable=SC2034  # read by the functions of setup.sh
REPOSITORY_OWNER=$(id -un) DOCKER_PUSHPULL_USERNAME=bot TODO=() ISOLATED_DOCKER_CONFIG=""

login_args() {  # usage: login_args <image name>; runs in a subshell, whose EXIT trap removes the Docker config
  rm -f "$T/args" "$T/key"
  (provider=$(checkRegistryConnection "$1") && dockerLoginIsolated "$provider" bot SECRET)
  cat "$T/args" 2>/dev/null
}

check_eq "GitHub" "[login][ghcr.io][-u][bot][--password-stdin]" "$(login_args ghcr.io/acme/odoo)"
check_eq "GitLab" "[login][registry.gitlab.com][-u][bot][--password-stdin]" "$(login_args registry.gitlab.com/acme/erp/odoo)"
check_eq "Docker Hub, user/project" "[login][-u][bot][--password-stdin]" "$(login_args acme/odoo)"
check_eq "Docker Hub, index.docker.io" "[login][-u][bot][--password-stdin]" "$(login_args index.docker.io/acme/odoo)"
check_eq "the key goes to stdin" SECRET "$(cat "$T/key")"
check_eq "an unknown registry is refused" "" "$(login_args registry.example.com/acme/odoo)"
check_eq "no Docker config is left" "" "$(find "$T" -name 'depcon-docker-config.*')"

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]

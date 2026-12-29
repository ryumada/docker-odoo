#!/usr/bin/env bash
set -e
# Category: Security
# Description: Safely writes secret files into .secrets/. Without --custom: a *.json file for the host's own scripts
#              (repository owner, 0600). With --custom: a file of CUSTOM_SECRETS_FILES, any type (JSON, P12, ...), owned
#              by the odoo user with 0400 as setup.sh does, so Odoo can still read it after its container restarts. If the
#              content changes, the old file stays as <filename>.previous. Prints "<size> <mtime>" of the new file.
# Usage: base64 -d < secret.b64 | ./scripts/save-secret-file.sh <filename.json>
#        base64 -d < secret.b64 | sudo ./scripts/save-secret-file.sh --custom <filename> <size in bytes>
# Dependencies: sudo, stat, mktemp, chmod, chown, mv, cmp

# Detect Repository Owner to run non-root commands as that user
CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || (cd "$CURRENT_DIR/.." && pwd))
REPOSITORY_OWNER=$(stat -c '%U' "$PATH_TO_ODOO")

# Deployment Control uses --custom. A version of this script without it refuses the name "--custom", and Deployment
# Control then asks to update docker-odoo.
saveCustomSecret() {
    local name="$1" size="$2" odoo_user="odoo" dir="$PATH_TO_ODOO/.secrets" file temp

    if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [[ "$name" == *".."* ]] ||
        [[ "$name" =~ ^(db_user|db_password|README\.md)$|\.(example|previous)$ ]]; then
        echo "Error: '$name' cannot be used as a custom secret filename." >&2
        return 1
    fi
    if [[ ! "$size" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: The size of the file in bytes is required." >&2
        return 1
    fi
    if [ "$(id -u)" -ne 0 ]; then
        echo "Error: --custom needs sudo, to give the file to the '$odoo_user' user." >&2
        return 1
    fi
    if ! id -u "$odoo_user" > /dev/null 2>&1; then
        echo "Error: This server has no '$odoo_user' user yet. Run setup.sh first." >&2
        return 1
    fi

    file="$dir/$name"
    if [ -d "$file" ]; then
        echo "Error: .secrets/$name is a folder. Remove it first." >&2
        return 1
    fi
    if [ ! -d "$dir" ]; then
        sudo -H -u "$REPOSITORY_OWNER" mkdir -m 700 "$dir"
    fi

    umask 077
    temp=$(mktemp "$dir/.tmp.XXXXXX")
    # shellcheck disable=SC2064  # $temp is local: expand it now
    trap "rm -f '$temp'" EXIT
    cat > "$temp"
    # A lost connection must not leave half a file in place
    if [ "$(stat -c '%s' "$temp")" != "$size" ]; then
        echo "Error: The file did not arrive complete. Nothing was changed." >&2
        return 1
    fi

    chown "$odoo_user":"$odoo_user" "$temp"
    chmod 400 "$temp"
    if [ -f "$file" ] && ! cmp -s "$temp" "$file"; then
        cp -p --remove-destination "$file" "$file.previous"
    fi
    mv -fT "$temp" "$file"
    trap - EXIT
    stat -c '%s %Y' "$file"
}

if [ "$1" = "--custom" ]; then
    saveCustomSecret "$2" "$3"
    exit 0
fi

TARGET_FILE="$1"

if [ -z "$TARGET_FILE" ]; then
    echo "Error: Target secret filename is required." >&2
    exit 1
fi

# Security: strictly allow single-level *.json filenames (no slashes, no '..', no hidden dotfiles)
if [[ ! "$TARGET_FILE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.json$ ]] || [[ "$TARGET_FILE" == *".."* ]]; then
    echo "Error: Invalid secret filename '$TARGET_FILE'. Only simple *.json filenames are allowed." >&2
    exit 1
fi

SECRETS_DIR="$PATH_TO_ODOO/.secrets"
FULL_PATH="$SECRETS_DIR/$TARGET_FILE"

# Ensure .secrets directory exists with strict 0700 permissions and repository ownership
if [ -n "$REPOSITORY_OWNER" ] && [ "$REPOSITORY_OWNER" != "$(whoami)" ]; then
    sudo -H -u "$REPOSITORY_OWNER" mkdir -p "$SECRETS_DIR"
    sudo -H -u "$REPOSITORY_OWNER" chmod 700 "$SECRETS_DIR"
else
    mkdir -p "$SECRETS_DIR"
    chmod 700 "$SECRETS_DIR"
fi

# Write content from stdin only (never accept secrets in CLI arguments)
umask 077
TEMP_FILE=$(mktemp "$SECRETS_DIR/.tmp.XXXXXX")
trap 'rm -f "$TEMP_FILE"' EXIT
cat > "$TEMP_FILE"

if [ ! -s "$TEMP_FILE" ]; then
    echo "Error: Empty secret payload received on stdin." >&2
    exit 1
fi

# Atomically move into place with 0600 permissions and repository ownership
if [ -n "$REPOSITORY_OWNER" ] && [ "$REPOSITORY_OWNER" != "$(whoami)" ]; then
    chown "$REPOSITORY_OWNER":"$(id -gn "$REPOSITORY_OWNER")" "$TEMP_FILE"
    chmod 600 "$TEMP_FILE"
    sudo -H -u "$REPOSITORY_OWNER" mv -f "$TEMP_FILE" "$FULL_PATH"
else
    chmod 600 "$TEMP_FILE"
    mv -f "$TEMP_FILE" "$FULL_PATH"
fi

trap - EXIT
echo "Successfully saved .secrets/$TARGET_FILE"

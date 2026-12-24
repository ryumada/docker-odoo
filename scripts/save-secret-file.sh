#!/usr/bin/env bash
set -e
# Category: Security
# Description: Safely writes JSON secret files into .secrets/ as repository owner with 0600 permissions.
# Usage: base64 -d < secret.b64 | ./scripts/save-secret-file.sh <filename.json>
# Dependencies: sudo, stat, mktemp, chmod, chown, mv

# Detect Repository Owner to run non-root commands as that user
CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || (cd "$CURRENT_DIR/.." && pwd))
REPOSITORY_OWNER=$(stat -c '%U' "$PATH_TO_ODOO")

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

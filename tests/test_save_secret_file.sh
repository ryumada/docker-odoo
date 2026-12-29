#!/usr/bin/env bash
set -o pipefail
# Category: Test
# Description: scripts/save-secret-file.sh: the *.json mode for the host's own scripts, and --custom for the files of
#              CUSTOM_SECRETS_FILES (any type, odoo user, 0400, complete or not at all, one old copy kept).
# Usage: ./tests/test_save_secret_file.sh
# Dependencies: bash, git, cmp
#
# Safe on a real machine: runs a copy of the script in one mktemp folder, with a fake id, chown and sudo.

readonly C_RESET="\033[0m" C_PASS="\033[0;32m" C_FAIL="\033[0;31m"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
passed=0 failed=0
pass() { echo -e "${C_PASS}  [PASS] $1${C_RESET}"; passed=$((passed + 1)); }
fail() { echo -e "${C_FAIL}  [FAIL] $1${C_RESET}"; failed=$((failed + 1)); }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi; }

T=$(mktemp -d "${TMPDIR:-/tmp}/test_save_secret.XXXXXX") || exit 3
trap 'rm -rf "$T"' EXIT
export T FAKE_UID=0 ODOO_USER=yes
mkdir -p "$T/bin" "$T/dep/scripts"
cp "$REPO/scripts/save-secret-file.sh" "$T/dep/scripts/"
cat > "$T/bin/id" <<'SH'
#!/usr/bin/env bash
if [ "$*" = "-u" ]; then echo "$FAKE_UID"; elif [ "$*" = "-u odoo" ]; then [ "$ODOO_USER" = yes ]; else exec /usr/bin/id "$@"; fi
SH
cat > "$T/bin/chown" <<'SH'
#!/usr/bin/env bash
echo "$1" >> "$T/chown"
SH
cat > "$T/bin/sudo" <<'SH'
#!/usr/bin/env bash
[ "$1" = -H ] && shift
[ "$1" = -u ] && shift 2
exec "$@"
SH
chmod +x "$T/bin/"*
PATH="$T/bin:$PATH"
S="$T/dep/.secrets"
save() { "$T/dep/scripts/save-secret-file.sh" "$@" 2> "$T/err"; }

echo "--custom"
head -c 3000 /dev/urandom > "$T/one"; head -c 2000 /dev/urandom > "$T/two"
out=$(save --custom cert.p12 3000 < "$T/one")
check_eq "a binary P12 is saved byte for byte" 0 "$(cmp "$T/one" "$S/cert.p12"; echo $?)"
check_eq "prints size and time" "$(stat -c '%s %Y' "$S/cert.p12")" "$out"
check_eq "mode 400 for the odoo user" "400 odoo:odoo" "$(stat -c %a "$S/cert.p12") $(cat "$T/chown")"
check_eq "a new .secrets folder is private" 700 "$(stat -c %a "$S")"
check_eq "a new file has no old copy" "" "$(find "$S" -name '*.previous')"
save --custom cert.p12 2000 < "$T/two" > /dev/null
check_eq "a changed file is replaced, the old one kept" "0 0" "$(cmp "$T/two" "$S/cert.p12"; echo -n "$? "; cmp "$T/one" "$S/cert.p12.previous"; echo $?)"
save --custom cert.p12 2000 < "$T/two" > /dev/null
check_eq "saving the same file again keeps the older copy" 0 "$(cmp "$T/one" "$S/cert.p12.previous"; echo $?)"
save --custom service_account 2 <<< "x" > /dev/null
check_eq "a name without extension" x "$(cat "$S/service_account")"

save --custom cert.p12 3000 < "$T/two" > /dev/null
check_eq "half a file changes nothing" "1 0" "$? $(cmp "$T/two" "$S/cert.p12"; echo $?)"
for name in db_user db_password README.md db_user.example cert.p12.previous ../.env a/b .hidden "a b" "a..b" "" --custom; do
  save --custom "$name" 2 <<< "x" > /dev/null
  check_eq "refused: '$name'" 1 "$?"
done
save --custom a.json <<< "{}" > /dev/null; check_eq "refused without a size" 1 "$?"
mkdir "$S/folder"
save --custom folder 2 <<< "x" > /dev/null; check_eq "refused: a folder" "1 0" "$? $(find "$S/folder" -type f | wc -l)"
FAKE_UID=1000 save --custom a.json 2 <<< "x" > /dev/null; check_eq "refused without sudo" 1 "$?"
ODOO_USER=no save --custom a.json 2 <<< "x" > /dev/null; check_eq "refused without the odoo user" 1 "$?"
check_eq "no temporary or unwanted file is left" "cert.p12 cert.p12.previous folder service_account" "$(find "$S" -mindepth 1 -printf '%f\n' | sort | paste -sd " ")"

echo "*.json for the host's scripts"
save gdrive_sa.json <<< '{"a": 1}' > /dev/null
check_eq "saved with mode 600" '{"a": 1} 600' "$(cat "$S/gdrive_sa.json") $(stat -c %a "$S/gdrive_sa.json")"
save cert2.p12 <<< "x" > /dev/null; check_eq "other names are refused" 1 "$?"

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
